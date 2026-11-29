# frozen_string_literal: true

module Telegram
  module WorkBot
    # Пометка лида спамом — единая механика для одиночной кнопки [🚫 Спам]
    # (SpamCallback) и массовой операции из дашборда (issue #288,
    # DashboardLeadSelection). Извлечена из SpamCallback, чтобы массовый
    # режим не дублировал логику.
    #
    # Эффект:
    #   1. LeadEvent → closed_lost + closed_at + метки spam_marked_by/at
    #      и список заблокированных контактов в metadata; контакт лида
    #      (email/телефон/visitor_token из metadata) — в SpamBlockedEntry
    #      локальной blocked-записью (issue #288): следующий сабмит с теми
    #      же реквизитами дропается гейтом. IP — suspect-карантин
    #      (issue #292, решение #291-Б): проходит общий кворум гейта (#286),
    #      мгновенного бана нет. Шаг атомарен под with_lock.
    #   2. В CRM: patch_entity(fc_is_spam: true) + set_note (best-effort).
    #   3. Удаляет якорные сообщения бота (anchor/dispatcher/deal_mirror).
    #      Шаги 2–3 — сеть, выполняются после снятия DB-блокировки (issue #290).
    #
    # Идемпотентно: повторный вызов по уже помеченному лиду — Result с
    # already=true, side effects не повторяются.
    class LeadSpamMarker
      Result = Struct.new(:ok, :already, :blocked_contacts, keyword_init: true)

      def initialize(lead:, actor:, client: Telegram::Client.new)
        @lead = lead
        @actor = actor
        @client = client
      end

      def call
        blocked = []
        @lead.with_lock do
          @lead.reload
          return Result.new(ok: false, already: true, blocked_contacts: []) if already_marked?

          # Бан контакта — локальные DB-upsert'ы SpamBlockedEntry, а не сеть:
          # остаются в локе, чтобы пометка и аудит-список коммитились одним
          # update! (иначе второй update вне лока гонялся бы с restore за
          # metadata). Таймаутов внешних API здесь нет.
          blocked = block_contact
          @lead.update!(
            current_stage: 'closed_lost',
            closed_at: Time.current,
            metadata: @lead.metadata.merge('spam_marked_by' => actor_mention,
                                           'spam_marked_at' => Time.current.iso8601,
                                           'spam_blocked_contacts' => blocked)
          )
        end

        # Сеть — вне DB-блокировки (issue #290): таймауты Topnlab/TG API не
        # держат лок. Гонки двойной пометки нет: повторный вызов отсекается
        # already_marked? внутри лока и сюда не доходит.
        tag_in_crm
        self.class.delete_anchor_messages(@lead, client: @client)
        Result.new(ok: true, already: false, blocked_contacts: blocked)
      end

      # Удаление якорных сообщений лида — общий шаг пометки спамом и
      # массового удаления (issue #288). Уникальные message_ids: anchor,
      # dispatcher, deal_mirror; Set-поведение через uniq — когда anchor ==
      # dispatcher (лид ещё в #ДИСПЕТЧЕРСКОЙ), дубля нет. Ошибки удаления
      # не роняют операцию (сообщение могло быть удалено раньше).
      def self.delete_anchor_messages(lead, client:)
        ids = [lead.anchor_message_id, lead.dispatcher_message_id, lead.deal_mirror_message_id].compact.uniq
        ids.each do |mid|
          client.delete_message(chat_id: lead.tg_chat_id, message_id: mid)
        rescue Telegram::Client::Error => e
          Rails.logger.warn("[LeadSpamMarker] delete_message(#{mid}) failed (ok if idempotent): #{e.message}")
        end
      end

      private

      def already_marked?
        @lead.current_stage == 'closed_lost' && @lead.metadata['spam_marked_by'].present?
      end

      # Бан контакта по metadata лида (SiteSource кладёт email/phone/ip и,
      # для чатовых лидов, visitor_token — issue #290). Возвращает список
      # "type:value" для аудита в metadata.
      #
      # IP — suspect, не blocked (issue #292, решение владельца #291-Б):
      # адрес — не человек. За CGNAT/прокси один адрес делят соседи, и
      # мгновенный бан по ручной пометке резал бы чужих людей; пометка
      # доверяет оператору в адресном смысле («адрес подозрителен»), но
      # карантин добирается до blocked только общим кворумом гейта (#286).
      # email/телефон/visitor_token уникальны за NAT — им мгновенный бан.
      def block_contact
        meta = @lead.metadata || {}
        SpamBlockedEntry.block_contact_locally!(
          email: meta['email'], phone: meta['phone'],
          visitor_token: meta['visitor_token'], ip: meta['ip'], ip_status: :suspect
        ).map { |entry| "#{entry.entry_type}:#{entry.value}" }
      end

      # Best-effort целиком: конструктор Topnlab::Client падает при пустом
      # TOPNLAB_API_KEY/TOPNLAB_BASE_URL, а лид к этому моменту уже помечен —
      # исключение не должно уезжать в callback-роутер (ревью PR #294).
      def tag_in_crm
        crm_id = @lead.lead_ref.try(:crm_id)
        return if crm_id.blank?

        topnlab = Topnlab::Client.new
        begin
          topnlab.patch_entity(id: crm_id.to_i, type: 'order', fields: { fc_is_spam: true })
        rescue StandardError => e
          Rails.logger.warn("[LeadSpamMarker] patch_entity failed: #{e.class}: #{e.message}")
        end

        begin
          topnlab.set_note(
            id: crm_id.to_i,
            type: 'order',
            note: "🚫 Спам по сообщению #{actor_mention} (#{Formatters::DateFormat.fmt_dt(Time.current)})",
            user_id: @actor.topnlab_user_id || ENV.fetch('TOPNLAB_FALLBACK_USER_ID', nil)
          )
        rescue StandardError => e
          Rails.logger.warn("[LeadSpamMarker] set_note failed: #{e.class}: #{e.message}")
        end
      rescue StandardError => e
        Rails.logger.warn("[LeadSpamMarker] tag_in_crm failed: #{e.class}: #{e.message}")
      end

      def actor_mention
        @actor.tg_username.present? ? "@#{@actor.tg_username}" : "tg_user_id=#{@actor.tg_user_id}"
      end
    end
  end
end
