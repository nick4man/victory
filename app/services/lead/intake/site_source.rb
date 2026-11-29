# frozen_string_literal: true

module Lead
  class Intake
    # Адаптер «лид с сайта victory62.org».
    # Обрабатывает 3 разных формы (различие в `source`):
    #   * site_form      — ContactFormsController (контакт, обратный звонок)
    #   * site_valuation — PropertyValuationsController (форма экспресс-оценки)
    #   * site_mortgage  — заявка на ипотеку (mortgage_application_notifier)
    #
    # CRM-карточку немедленно не создаёт: заявка уходит в CRM позже через
    # модерацию CrmCards → CrmCards::LeadExporter → Topnlab::Client#import_client
    # (единственный путь записи, см. spec/services/crm_cards/single_write_path_spec.rb).
    # Возвращает (lead_ref, metadata).
    class SiteSource
      def initialize(source)
        @source = source
      end

      def call(payload)
        # === A7 Phase 1 gate: skip / mark known identities ===
        # Если submitter — staff (agent/admin), skip lead generation полностью:
        # это test/internal submission, не должен попасть в TG-группу как лид.
        # Если submitter — known client (вернувшийся), отметим в meta и
        # повысим priority (warm baseline) — agent видит что не cold contact.
        #
        # Issue #214: явный тест-флаг (probe-прогон чат-бота) ПЕРЕОПРЕДЕЛЯЕТ
        # staff-skip — сотрудник, гоняющий бота со своим телефоном, должен
        # получить тестовую карточку в тестовом чате, а не тишину. Боевой
        # маршрут без флага — прежний (skip для staff).
        test_mode = payload[:test] == true
        known_user = find_known_user(payload)
        if !test_mode && (known_user&.role_agent? || known_user&.role_admin?)
          Rails.logger.info(
            "[Lead::Intake::SiteSource] skipping internal staff submission " \
            "user=#{known_user.id} role=#{known_user.role}"
          )
          return nil  # Intake.call видит nil → не создаёт LeadEvent
        end

        lead_ref = lead_ref_for(payload)
        meta = {
          'name'         => payload[:name].presence || payload[:client_name].presence || 'Без имени',
          'phone'        => normalize_phone(payload[:phone]),
          'email'        => payload[:email].to_s.strip.presence,
          'summary'      => build_summary(payload),
          'budget'       => payload[:budget].presence,
          'priority'     => payload[:priority].to_s.presence,      # high/urgent → LeadAnnouncer badge
          'service_type' => normalize_service_type(payload),       # express/investment/cma/buyer_scan → badge
          'test'         => payload[:test] == true,                # тест-прогон → тестовый TG-чат (issue #214)
          'origin'       => payload[:origin].presence,
          'utm'          => payload[:utm].presence,
          # IP/UA источника — на карточку лида для спам-триажа (issue #275).
          # Формы и чатовые тулы пишут их на Inquiry/PropertyValuation;
          # у TG-лидов их нет. Sentinel-заглушки — не факт, не выводим.
          'ip'           => client_ip(lead_ref),
          'user_agent'   => client_user_agent(lead_ref),
          # Signed-cookie посетителя (issue #290): LeadSpamMarker банит его
          # при пометке спамом — следующий сабмит с той же cookie дропается
          # гейтом. Чат-цепочка: MessagesController → LlmReplyJob thread-local
          # → Inquiry/PropertyValuation → payload интейка.
          'visitor_token' => payload[:visitor_token].to_s.strip.presence,
          'raw'          => payload.to_h.except(:name, :phone, :email)
        }.compact

        if known_user&.role_client?
          meta['returning_client'] = true
          meta['returning_client_user_id'] = known_user.id
          # Don't override priority если qualify_lead уже выставил 'urgent'
          meta['priority'] ||= 'high'
          Rails.logger.info(
            "[Lead::Intake::SiteSource] returning client user=#{known_user.id} marked warm"
          )
        end

        [lead_ref, meta]
      end

      private

      # Технические заглушки, которые EstimatePropertyValuation писал вместо
      # реальных IP/UA до issue #275. Placeholder — не факт источника: на
      # карточке он ввёл бы диспетчера в заблуждение при спам-триаже.
      SENTINEL_IP = '0.0.0.0'
      SENTINEL_UA = 'chat-bot'

      def client_ip(lead_ref)
        ip = lead_ref.try(:ip_address).presence
        ip unless ip == SENTINEL_IP
      end

      def client_user_agent(lead_ref)
        ua = lead_ref.try(:user_agent).presence
        ua unless ua == SENTINEL_UA
      end

      # Lookup User по normalized email и phone (last 10 digits).
      # Matched на active=true + deleted_at=nil (excludes soft-deleted accounts).
      def find_known_user(payload)
        scope = User.where(active: true, deleted_at: nil)

        email = payload[:email].to_s.strip.downcase
        if email.present?
          user = scope.find_by('LOWER(email) = ?', email)
          return user if user
        end

        phone_digits = payload[:phone].to_s.gsub(/\D/, '').last(10)
        if phone_digits.length == 10
          user = scope.where('phone LIKE ?', "%#{phone_digits}").first
          return user if user
        end

        nil
      rescue StandardError => e
        Rails.logger.warn("[Lead::Intake::SiteSource] find_known_user error: #{e.class}: #{e.message}")
        nil
      end

      # Привязка к существующей сайтовой сущности:
      #   * site_valuation — PropertyValuation (валюация на сайте)
      #   * site_form/site_mortgage — Inquiry (универсальная форма)
      #   * fallback (если ничего не передали) — также Inquiry, чтобы не создавать
      #     BuyerOrder без crm_id (он требует NOT NULL crm_id из CRM).
      def lead_ref_for(payload)
        if @source == 'site_valuation' && payload[:valuation_id].present?
          PropertyValuation.find_by(id: payload[:valuation_id]) || fallback_inquiry(payload)
        elsif payload[:inquiry_id].present?
          Inquiry.find_by(id: payload[:inquiry_id]) || fallback_inquiry(payload)
        elsif payload[:property_id].present?
          Property.find_by(id: payload[:property_id]) || fallback_inquiry(payload)
        else
          fallback_inquiry(payload)
        end
      end

      # Если форма из неизвестного источника (тесты, ручной вызов) — создаём
      # минимальный Inquiry, чтобы LeadEvent.lead_ref не был nil.
      # Thread-local-флаг предотвращает рекурсию: Inquiry#after_create_commit
      # сам вызывает Lead::Intake, и без флага мы получили бы бесконечный цикл.
      #
      # Phase 4H — populate client_phone_e164 + client_email_norm + attribution_source
      # для cross-channel ClientResolver match (TG-DM → existing site-form lead).
      def fallback_inquiry(payload)
        Thread.current[:skip_workbot_push] = true
        Inquiry.create!(
          inquiry_type: 'quick_inquiry',
          name:         payload[:name].to_s.presence || 'Без имени',
          phone:        digits(payload[:phone]),
          email:        payload[:email].to_s.strip.presence,
          message:      payload[:summary].to_s.presence || payload[:message].to_s.presence || 'Лид через Telegram-бот',
          source:       @source,
          status:       'new',
          client_phone_e164: Lead::Intake::ClientResolver.normalize_phone(payload[:phone]),
          client_email_norm: Lead::Intake::ClientResolver.normalize_email(payload[:email]),
          attribution_source: @source,
          # Issue #214: fallback-лид тест-прогона тоже помечаем — иначе он
          # ушёл бы в CRM-синк/назначение агенту как боевой.
          metadata:     payload[:test] == true ? { 'test' => true } : {}
        )
      ensure
        Thread.current[:skip_workbot_push] = false
      end

      def digits(phone)
        phone.to_s.gsub(/\D/, '')
      end

      def build_summary(payload)
        return payload[:summary].to_s if payload[:summary].present?
        return payload[:message].to_s if payload[:message].present?
        case @source
        when 'site_valuation'
          "Запрос оценки: #{payload[:address] || payload[:property_address]}, #{payload[:area]} м², #{payload[:rooms]}-комн"
        when 'site_mortgage'
          "Заявка на ипотеку: сумма #{payload[:loan_amount]}, срок #{payload[:term_years]} лет"
        else
          'Заявка с сайта'
        end
      end

      def normalize_phone(phone)
        return nil if phone.blank?
        digits = phone.to_s.gsub(/\D/, '')
        digits = "7#{digits[1..]}" if digits.start_with?('8') && digits.length == 11
        return phone.to_s if digits.length < 10
        "+#{digits}"
      end

      # Service-type: какой апсейл-вариант оценки/услуги клиент выбрал в чате
      # (см. ChatTools::QualifyLead). Default — express для site_valuation
      # формы (она по природе express-оценка). Для site_form/site_mortgage
      # — nil, badge не будет показан.
      ALLOWED_SERVICE_TYPES = %w[express investment cma buyer_scan].freeze
      def normalize_service_type(payload)
        raw = payload[:service_type].to_s.strip
        return raw if ALLOWED_SERVICE_TYPES.include?(raw)
        return 'express' if @source == 'site_valuation'
        nil
      end

      def mask_phone(phone)
        n = normalize_phone(phone)
        return nil if n.blank?
        "#{n[0..3]}***#{n[-2..]}"
      end
    end
  end
end
