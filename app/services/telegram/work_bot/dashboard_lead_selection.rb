# frozen_string_literal: true

module Telegram
  module WorkBot
    # Issue #288 — режим массового выделения лидов в drill-down списке
    # дашборда и операции над выбранными: «удалить выбранных» (soft-delete +
    # удаление якорных сообщений) и «пометить спамом» (LeadSpamMarker:
    # closed_lost + CRM-тег + бан контакта в SpamBlockedEntry).
    #
    # Выбор хранится в Rails.cache по tg_user.id (TTL 1ч): callback_data
    # Telegram ограничен 64 байтами и не может нести набор id, а страницы
    # списка листаются — состояние обязано переживать навигацию.
    #
    # callback_data (маршрутизация — DashboardDrillCallback, ветка 'leadsel'):
    #   dashboard:leadsel:p:<page>          — страница выбора
    #   dashboard:leadsel:t:<id>:<page>     — переключить лид
    #   dashboard:leadsel:all:<page>        — выбрать всех на странице
    #   dashboard:leadsel:none:<page>       — снять выбор
    #   dashboard:leadsel:del:<page>[:yes]  — confirm → массовое удаление
    #   dashboard:leadsel:spam:<page>[:yes] — confirm → массовая пометка спамом
    class DashboardLeadSelection
      Result = Struct.new(:text, :keyboard, keyword_init: true)

      TTL = 1.hour

      def initialize(tg_user:, client: Telegram::Client.new)
        @tg_user = tg_user
        @client = client
      end

      def selected_ids
        Array(Rails.cache.read(cache_key)).map(&:to_i)
      end

      def toggle(lead_id, page:)
        ids = selected_ids
        ids.include?(lead_id.to_i) ? ids.delete(lead_id.to_i) : ids << lead_id.to_i
        write(ids)
        render(page)
      end

      def select_page(page)
        write((selected_ids + page_lead_ids(page)).uniq)
        render(page)
      end

      def clear(page)
        write([])
        render(page)
      end

      # Страница выбора: тот же scope и сортировка, что у списка лидов
      # (DashboardListPage), — страницы совпадают один в один.
      def render(page)
        page = clamp_page(page)
        leads = leads_scope.offset((page - 1) * DashboardPagination::PAGE_SIZE)
                           .limit(DashboardPagination::PAGE_SIZE)
        selected = selected_ids
        Result.new(
          text: "☑️ <b>Выбор лидов</b>\n\nОтмечено: <b>#{selected.size}</b> · " \
                "страница #{page}/#{total_pages}\nТап по лиду — отметить/снять.",
          keyboard: { inline_keyboard: toggle_rows(leads, selected, page) + select_footer(page, selected.size) }
        )
      end

      # Один confirm-экран на операцию (критерий приёмки #288).
      def confirm(action, page)
        count = selected_ids.size
        return empty_result(page) if count.zero?

        question, consequence, button = confirm_copy(action, count)
        Result.new(
          text: "#{question}\n\n#{consequence}",
          keyboard: { inline_keyboard: [
            [{ text: button, callback_data: "dashboard:leadsel:#{action}:#{page}:yes" }],
            [{ text: '✖️ Отмена', callback_data: "dashboard:leadsel:p:#{page}" }]
          ] }
        )
      end

      # Массовое удаление: soft-delete (правило #1) + удаление якорных
      # сообщений бота. Уже удалённые (гонка двух менеджеров) пропускаются.
      def perform_delete(actor:, page:)
        deleted = 0
        selected_leads.find_each do |lead|
          removed = false
          lead.with_lock do
            lead.reload
            unless lead.deleted_at?
              lead.update!(deleted_at: Time.current,
                           metadata: lead.metadata.merge('deleted_by' => actor_mention(actor)))
              removed = true
            end
          end
          next unless removed

          LeadSpamMarker.delete_anchor_messages(lead, client: @client)
          deleted += 1
        end
        write([])
        done_result("🗑 <b>Удалено лидов: #{deleted}.</b>\n\nЗаписи скрыты из списков и дашборда (soft-delete), " \
                    'якорные сообщения удалены.', page)
      end

      # Массовая пометка спамом — тот же LeadSpamMarker, что у одиночной
      # кнопки [🚫 Спам]: closed_lost + CRM-тег + бан контакта в блэклист.
      def perform_spam(actor:, page:)
        marked = 0
        already = 0
        selected_leads.find_each do |lead|
          result = LeadSpamMarker.new(lead: lead, actor: actor, client: @client).call
          result.already ? already += 1 : marked += 1
        end
        write([])
        text = "🚫 <b>Помечено спамом: #{marked}.</b> Контакты внесены в блэклист."
        text += "\nУже были помечены ранее: #{already}." if already.positive?
        done_result(text, page)
      end

      private

      def confirm_copy(action, count)
        if action == 'spam'
          ["🚫 <b>Пометить выбранные лиды спамом (#{count})?</b>",
           'Лиды закроются как проигранные, якорные сообщения будут удалены, ' \
           'а их контакты (email/телефон/IP) попадут в блэклист — следующие сабмиты с них не дойдут.',
           '✅ Да, пометить спамом']
        else
          ["🗑 <b>Удалить выбранные лиды (#{count})?</b>",
           'Лиды скроются из списков и дашборда (soft-delete), якорные сообщения будут удалены. ' \
           'Восстановить можно в разделе «🗑 Спам».',
           '✅ Да, удалить']
        end
      end

      def done_result(text, page)
        Result.new(text: text, keyboard: { inline_keyboard: [
          [{ text: '⬅️ К списку лидов', callback_data: DashboardPagination.leads_page_callback(page) }]
        ] })
      end

      def empty_result(page)
        Result.new(text: '⚠️ Ничего не выбрано.',
                   keyboard: { inline_keyboard: [[{ text: '⬅️ К выбору', callback_data: "dashboard:leadsel:p:#{page}" }]] })
      end

      # Выборка операций — только существующие открытые боевые лиды из выбора:
      # staff_test и уже удалённые отсекаются scope'ом, гонки — lock'ами выше.
      def selected_leads
        LeadEvent.open.real.where(id: selected_ids)
      end

      def leads_scope
        LeadEvent.open.real.order(updated_at: :desc, id: :desc)
      end

      def page_lead_ids(page)
        leads_scope.offset((clamp_page(page) - 1) * DashboardPagination::PAGE_SIZE)
                   .limit(DashboardPagination::PAGE_SIZE)
                   .pluck(:id)
      end

      def total_pages
        @total_pages ||= [(leads_scope.count / DashboardPagination::PAGE_SIZE.to_f).ceil, 1].max
      end

      def clamp_page(page)
        DashboardPagination.normalize_page(page).clamp(1, total_pages)
      end

      # Кнопка-toggle несёт текущую страницу: перерендер после тапа
      # остаётся на ней же (сортировка списка детерминирована).
      # Имя лида — user input из публичных форм: укорачиваем сырое и
      # экранируем (issue #290) — произвольная строка с «<» ломает payload
      # при parse_mode HTML, а обрезанная HTML-сущность — тоже.
      def toggle_rows(leads, selected, page)
        leads.map do |lead|
          name = ERB::Util.html_escape(((lead.metadata || {})['name'].presence || "Лид ##{lead.id}").truncate(45))
          mark = selected.include?(lead.id) ? '✅' : '⬜'
          [{ text: "#{mark} #{name} (##{lead.id})",
             callback_data: "dashboard:leadsel:t:#{lead.id}:#{page}" }]
        end
      end

      def select_footer(page, selected_count)
        rows = [
          [
            { text: '☑️ Все на странице', callback_data: "dashboard:leadsel:all:#{page}" },
            { text: '⬜ Снять выбор', callback_data: "dashboard:leadsel:none:#{page}" }
          ]
        ]
        if selected_count.positive?
          rows << [
            { text: "🗑 Удалить (#{selected_count})", callback_data: "dashboard:leadsel:del:#{page}" },
            { text: "🚫 Спам (#{selected_count})", callback_data: "dashboard:leadsel:spam:#{page}" }
          ]
        end
        rows << [{ text: '✖️ Отмена', callback_data: DashboardPagination.leads_page_callback(page) }]
        rows << DashboardPagination.nav_row('leadsel', page, total_pages)
        rows
      end

      def cache_key
        "dashboard:leadsel:#{@tg_user.id}"
      end

      def write(ids)
        Rails.cache.write(cache_key, ids.uniq, expires_in: TTL)
      end

      def actor_mention(actor)
        actor.tg_username.present? ? "@#{actor.tg_username}" : "tg_user_id=#{actor.tg_user_id}"
      end
    end
  end
end
