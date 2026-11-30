# frozen_string_literal: true

module Telegram
  module WorkBot
    # Issue #288 — раздел «🚫 Блэклист» в дашборде: управление локальными
    # записями SpamBlockedEntry (source=local) — контакты, забаненные
    # пометкой лидов спамом, ручные баны доменов/IP и автоблоки гейта.
    #
    # Фидовые записи (source != local) показаны только счётчиком (read-only):
    # их статусом владеет синк фидов, из бота они не снимаются.
    #
    # «Вытащить из блэклиста» — soft-delete записи (deleted_at по модели):
    # default_scope not_deleted перестаёт её видеть, и контакт снова проходит
    # гейт. Через confirm-экран: снятие бана — изменение защиты.
    #
    # callback_data (маршрутизация — DashboardDrillCallback, ветка 'blacklist'):
    #   dashboard:drill:blacklist                  — страница 1
    #   dashboard:blacklist:p:<page>               — страница списка
    #   dashboard:blacklist:del:<id>:<page>        — confirm снятия бана
    #   dashboard:blacklist:del:<id>:<page>:yes    — снять бан
    class DashboardBlacklist
      Result = Struct.new(:text, :keyboard, keyword_init: true)

      TYPE_LABELS = {
        'domain' => 'домен', 'url' => 'URL', 'ip' => 'IP',
        'email' => 'email', 'phone' => 'телефон', 'visitor_token' => 'visitor'
      }.freeze

      def initialize(page: 1)
        @page = DashboardPagination.normalize_page(page)
      end

      def call
        page = @page.clamp(1, total_pages)
        entries = local_scope.offset((page - 1) * DashboardPagination::PAGE_SIZE)
                             .limit(DashboardPagination::PAGE_SIZE)
        Result.new(
          text: "🚫 <b>Блэклист</b>\n\nЛокальных записей: <b>#{local_count}</b> · страница #{page}/#{total_pages}\n" \
                "Фидовых (read-only, управляются синком): #{feed_count}\n" \
                'Тап по записи — снять бан (контакт снова проходит гейт).',
          keyboard: { inline_keyboard: entry_rows(entries, page) + footer(page) }
        )
      end

      def confirm_remove(entry_id, page)
        entry = SpamBlockedEntry.find_by(id: entry_id)
        return not_found(page) if entry.nil?
        return read_only(entry, page) unless entry.source == 'local'

        Result.new(
          text: "🚫 <b>Снять бан с записи?</b>\n\n#{entry_label(entry, max_value: 200)}\n\n" \
                'Контакт/адрес снова начнёт проходить антиспам-гейт.',
          keyboard: { inline_keyboard: [
            [{ text: '✅ Да, снять бан', callback_data: "dashboard:blacklist:del:#{entry.id}:#{page}:yes" }],
            [{ text: '✖️ Отмена', callback_data: DashboardPagination.page_callback('blacklist', page) }]
          ] }
        )
      end

      # Снятие бана — soft-delete записи (deleted_at): default_scope её
      # скрывает, contact_blocked?/ip_blocked? перестают матчить. CIDR-кеш
      # сбрасываем, иначе ip_blocked? держал бы подсеть до TTL (как в
      # Admin::SpamBlockedEntriesController#destroy).
      def remove(entry_id, actor:, page:)
        entry = SpamBlockedEntry.find_by(id: entry_id)
        return not_found(page) if entry.nil?
        return read_only(entry, page) unless entry.source == 'local'

        entry.update_columns(deleted_at: Time.current, updated_at: Time.current)
        Rails.cache.delete(SpamBlockedEntry::CIDR_CACHE_KEY) if entry.entry_type_ip?
        # PII (email/телефон) в info-лог не пишем (issue #290): type + короткий
        # digest достаточны для аудита и сверки с записью.
        digest = SpamBlockedEntry.digest_for(entry.value).first(8)
        Rails.logger.info("[DashboardBlacklist] entry ##{entry.id} (#{entry.entry_type}:#{digest}) " \
                          "unblocked by #{actor_mention(actor)}")
        Result.new(
          text: "✅ <b>Бан снят:</b> #{entry_label(entry, max_value: 200)}\n\nЗапись удалена из блэклиста (soft-delete).",
          keyboard: { inline_keyboard: [
            [{ text: '⬅️ К блэклисту', callback_data: DashboardPagination.page_callback('blacklist', page) }]
          ] }
        )
      end

      private

      def local_scope
        SpamBlockedEntry.where(source: 'local').order(updated_at: :desc, id: :desc)
      end

      def local_count
        @local_count ||= local_scope.count
      end

      def feed_count
        @feed_count ||= SpamBlockedEntry.where.not(source: 'local').count
      end

      def total_pages
        @total_pages ||= [(local_count / DashboardPagination::PAGE_SIZE.to_f).ceil, 1].max
      end

      def entry_rows(entries, page)
        entries.map do |entry|
          [{ text: "✖️ #{entry_label(entry, max_value: 40)}",
             callback_data: "dashboard:blacklist:del:#{entry.id}:#{page}" }]
        end
      end

      # value — user input из публичных форм: экранируем, иначе произвольная
      # строка с «<» ломает edit_message_text при parse_mode HTML (issue #290).
      # Экранированный вид одинаково уходит и в текст, и в кнопки.
      # max_value укорачивает СЫРОЕ значение до экранирования: резать
      # экранированную строку нельзя — обрезанная HTML-сущность («&l»)
      # снова ломает разбор разметки.
      def entry_label(entry, max_value: nil)
        label = TYPE_LABELS[entry.entry_type] || entry.entry_type
        status = entry.status_blocked? ? '' : ' (карантин)'
        value = entry.value.to_s
        value = value.truncate(max_value) if max_value
        "#{label}: #{ERB::Util.html_escape(value)}#{status}"
      end

      def footer(page)
        [DashboardPagination.nav_row('blacklist', page, total_pages),
         [{ text: '⬅️ Назад', callback_data: 'dashboard:back' },
          { text: '🔄 Обновить', callback_data: DashboardPagination.page_callback('blacklist', page) }]]
      end

      def not_found(page)
        Result.new(text: '⚠️ Запись не найдена (возможно, уже снята).',
                   keyboard: { inline_keyboard: [
                     [{ text: '⬅️ К блэклисту', callback_data: DashboardPagination.page_callback('blacklist', page) }]
                   ] })
      end

      def read_only(entry, page)
        Result.new(text: "ℹ️ Запись #{entry_label(entry, max_value: 200)} — фидовая (source=#{entry.source}), " \
                         'из бота не снимается (read-only).',
                   keyboard: { inline_keyboard: [
                     [{ text: '⬅️ К блэклисту', callback_data: DashboardPagination.page_callback('blacklist', page) }]
                   ] })
      end

      def actor_mention(actor)
        return 'system' if actor.nil?

        actor.tg_username.present? ? "@#{actor.tg_username}" : "tg_user_id=#{actor.tg_user_id}"
      end
    end
  end
end
