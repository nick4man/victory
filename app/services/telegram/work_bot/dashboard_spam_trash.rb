# frozen_string_literal: true

module Telegram
  module WorkBot
    # Issue #288 — раздел «🗑 Спам» в дашборде: спам-корзина лидов.
    #
    # Показывает лиды, скрытые из рабочих списков: soft-deleted (deleted_at)
    # и помеченные спамом (metadata.spam_marked_by — они closed_lost, но в
    # корзине видны явно). Восстановление («♻️») снимает deleted_at, а у
    # спам-помеченных дополнительно переоткрывает лид (stage → new) и
    # откатывает CRM-тег fc_is_spam (issue #292, решение #291-Б): иначе
    # восстановленный лид оставался бы спамом в Topnlab. Переоткрытие
    # обязательно: иначе лид остался бы невидимым в рабочих выборках.
    # Якорные сообщения в TG не пересоздаются — восстановленный лид виден
    # в дашборде и выборках, этого достаточно для триажа (пересоздание —
    # отдельная история).
    #
    # Восстановление лида НЕ снимает бан с его контакта — блэклист
    # управляется отдельным разделом (DashboardBlacklist).
    #
    # callback_data (маршрутизация — DashboardDrillCallback, ветка 'spam'):
    #   dashboard:drill:spam             — страница 1
    #   dashboard:spam:p:<page>          — страница корзины
    #   dashboard:spam:restore:<id>:<page> — восстановить лид
    class DashboardSpamTrash
      Result = Struct.new(:text, :keyboard, keyword_init: true)

      def initialize(page: 1)
        @page = DashboardPagination.normalize_page(page)
      end

      def call
        page = @page.clamp(1, total_pages)
        leads = scope.offset((page - 1) * DashboardPagination::PAGE_SIZE)
                     .limit(DashboardPagination::PAGE_SIZE)
        Result.new(
          text: "🗑 <b>Спам-корзина</b>\n\nЛидов в корзине: <b>#{count}</b> · страница #{page}/#{total_pages}\n" \
                'Тап по лиду — восстановить (вернётся в рабочие списки).',
          keyboard: { inline_keyboard: lead_rows(leads, page) + footer(page) }
        )
      end

      def restore(lead_id, actor:, page:)
        lead = LeadEvent.unscoped.find_by(id: lead_id)
        return Result.new(text: '⚠️ Лид не найден.', keyboard: back_keyboard(page)) if lead.nil?
        if lead.staff_test?
          return Result.new(text: "🧪 Лид ##{lead.id} — тестовый (probe), восстановление недоступно.",
                            keyboard: back_keyboard(page))
        end

        spam_marked = false
        lead.with_lock do
          lead.reload
          spam_marked = lead.metadata['spam_marked_by'].present?
          lead.update!(restore_attrs(lead, actor))
        end
        untag_spam_in_crm(lead) if spam_marked
        Result.new(
          text: "♻️ <b>Лид ##{lead.id} восстановлен.</b>\n\nЛид снова виден в рабочих списках и дашборде. " \
                'Бан его контакта в блэклисте при этом сохраняется — снимается в разделе «🚫 Блэклист».',
          keyboard: back_keyboard(page)
        )
      end

      private

      # deleted_at у спам-помеченного лида обычно нет (он closed_lost, а не
      # удалён) — поэтому одного снятия deleted_at мало: переоткрываем,
      # иначе лид останется невидимым в рабочих выборках (.open).
      def restore_attrs(lead, actor)
        meta = lead.metadata.merge('restored_by' => actor_mention(actor),
                                   'restored_at' => Time.current.iso8601)
        attrs = { deleted_at: nil, metadata: meta }
        if lead.metadata['spam_marked_by'].present?
          attrs[:current_stage] = 'new'
          attrs[:closed_at] = nil
          attrs[:metadata] = meta.except('spam_marked_by', 'spam_marked_at')
        end
        attrs
      end

      # Откат CRM-тега спама (issue #292, решение #291-Б) — зеркало
      # LeadSpamMarker#tag_in_crm, best-effort по его же образцу: падение
      # Topnlab не роняет восстановление — лид уже возвращён локально,
      # а тег в CRM оператор снимет руками по warn-логу.
      def untag_spam_in_crm(lead)
        crm_id = lead.lead_ref.try(:crm_id)
        return if crm_id.blank?

        Topnlab::Client.new.patch_entity(id: crm_id.to_i, type: 'order', fields: { fc_is_spam: false })
      rescue StandardError => e
        Rails.logger.warn("[DashboardSpamTrash] patch_entity(fc_is_spam: false) failed: #{e.class}: #{e.message}")
      end

      # Корзина: soft-deleted ИЛИ спам-помеченные, без probe-записей
      # (issue #214 — staff_test в операционных разделах не показываем).
      def scope
        LeadEvent.unscoped.where(staff_test: false)
                 .where("deleted_at IS NOT NULL OR metadata ? 'spam_marked_by'")
                 .order(Arel.sql('deleted_at DESC NULLS LAST'), updated_at: :desc, id: :desc)
      end

      def count
        @count ||= scope.count
      end

      def total_pages
        @total_pages ||= [(count / DashboardPagination::PAGE_SIZE.to_f).ceil, 1].max
      end

      # Имя лида — user input из публичных форм: укорачиваем сырое и
      # экранируем (issue #290) — произвольная строка с «<» ломает payload
      # при parse_mode HTML, а обрезанная HTML-сущность — тоже.
      def lead_rows(leads, page)
        leads.map do |lead|
          name = ERB::Util.html_escape(((lead.metadata || {})['name'].presence || "Лид ##{lead.id}").truncate(45))
          state = lead.deleted_at? ? 'удалён' : 'спам'
          [{ text: "♻️ #{name} (##{lead.id}) · #{state}",
             callback_data: "dashboard:spam:restore:#{lead.id}:#{page}" }]
        end
      end

      def footer(page)
        [DashboardPagination.nav_row('spam', page, total_pages),
         [{ text: '⬅️ Назад', callback_data: 'dashboard:back' },
          { text: '🔄 Обновить', callback_data: DashboardPagination.page_callback('spam', page) }]]
      end

      def back_keyboard(page)
        { inline_keyboard: [[{ text: '⬅️ К спам-корзине', callback_data: DashboardPagination.page_callback('spam', page) }]] }
      end

      def actor_mention(actor)
        actor.tg_username.present? ? "@#{actor.tg_username}" : "tg_user_id=#{actor.tg_user_id}"
      end
    end
  end
end
