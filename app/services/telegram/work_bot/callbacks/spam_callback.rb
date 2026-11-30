# frozen_string_literal: true

module Telegram
  module WorkBot
    module Callbacks
      # Клик [🚫 Спам] под якорной карточкой — пометить лид как спам.
      # callback_data: "spam:<lead_event_id>"
      #
      # Механика — в LeadSpamMarker (issue #288): CRM-тег fc_is_spam, удаление
      # якорных сообщений, бан контакта лида в SpamBlockedEntry (следующий
      # сабмит с тех же реквизитов дропается гейтом) и закрытие лида как
      # closed_lost. Здесь остаётся только callback-обвязка.
      #
      # Manager-only — деструктивная операция.
      class SpamCallback < Base
        manager_only

        def handle
          # Phase 14 Iter 53 — вся мутация под with_lock внутри маркера:
          # параллельные /spam vs /assign vs /stage не race'ят; повторный
          # клик видит closed_lost + spam_marked_by и идемпотентно пропускается.
          result = LeadSpamMarker.new(lead: lead_event, actor: tg_user, client: client).call
          if result.already
            ack('ℹ️ Уже помечено как спам')
          else
            ack('🚫 Помечено как спам')
          end
        end
      end
    end
  end
end
