# frozen_string_literal: true

module Chat
  # POSTs from the public chat widget. Saves the user message, broadcasts
  # an immediate echo so the widget can render it without optimistic UI,
  # then enqueues LlmReplyJob for the asynchronous LLM response.
  #
  # Light rate-limit: 5 messages/minute per visitor_token via Redis.
  class MessagesController < ApplicationController
    include Chat::PageContextParams
    include Chat::TestModeResolution

    skip_before_action :verify_authenticity_token, only: %i[create], raise: false

    RATE_LIMIT_PER_MINUTE = 5

    def create
      conv = Conversation.for_visitor(current_visitor_token).open_state.first
      conv ||= Conversation.create!(
        visitor_token:   current_visitor_token,
        user_id:         current_user&.id,
        status:          :active,
        last_message_at: Time.current,
        # Тест-контур (issue #214/#229/#249): probe-cookie из #228, кран
        # ENV и доверенные origin/IP — все сводятся к metadata-маркеру.
        metadata:        conversation_test_metadata
      )

      # Кран/origin/IP включились посреди разговора — дорисовываем маркер,
      # иначе POST-создание диалога работало бы, а GET — нет.
      ensure_conversation_test_mode!(conv)

      return render(json: { error: 'rate_limited' }, status: :too_many_requests) if rate_limited?

      body = params[:body].to_s.strip
      return render(json: { error: 'empty_body' }, status: :unprocessable_entity) if body.empty?
      return render(json: { error: 'too_long' },   status: :unprocessable_entity) if body.length > 2000

      # Контекст страницы на момент вопроса — виджет шлёт его с каждым POST,
      # посетитель мог уйти на другую страницу после открытия чата.
      page_ctx = extract_page_params
      stamp_page(conv, page_ctx) if page_ctx

      msg = ChatMessage.create!(
        conversation: conv,
        role:         :user,
        body:         body,
        author:       current_user,
        metadata:     message_metadata(page_ctx)
      )

      ConversationChannel.broadcast_to(conv,
        type:    'message',
        message: serialize(msg)
      )

      spam = Llm::SpamFilter.classify(body, ip: request.remote_ip, visitor_token: current_visitor_token)
      if spam.action == :drop
        # тихий дроп: ни ответа, ни LLM, ни лида — спамер не должен узнать,
        # что канал жив. Событие остаётся в metadata конверсации для разбора,
        # само сообщение исключается из history_for_llm (иначе следующий
        # вопрос посетителя тащил спам в контекст LLM — токены и джейлбрейк-
        # поверхность). Эхо посетителю уже ушло, роль менять поздно.
        msg.update_columns(metadata: (msg.metadata || {}).merge('excluded_from_llm' => true))
        record_security_event(conv, spam.reason, body)
        # в лог — только причина и ссылки на записи: excerpt мог содержать
        # телефон/PII, а стабильный visitor-token + IP — идентификаторы людей
        Rails.logger.warn("[SpamFilter] дроп: reason=#{spam.reason} conversation_id=#{conv.id} message_id=#{msg.id}")
        return render(json: { ok: true, message_id: msg.id }, status: :created)
      end

      verdict = Llm::ScopeGuard.classify(body)
      if verdict == :allowed
        # page-контекст передаём снимком конкретного сообщения: пока job
        # в очереди, посетитель может отправить следующее сообщение уже с
        # другой страницы — оно не должно перезаписать контекст этого.
        LlmReplyJob.perform_later(conv.id, msg.id)
      else
        post_static_reply(conv, verdict, body)
      end

      render json: { ok: true, message_id: msg.id }, status: :created
    rescue ActiveRecord::RecordInvalid => e
      render json: { error: e.message }, status: :unprocessable_entity
    end

    private

    # Снимок контекста запроса на сообщении: страница на момент вопроса +
    # IP/UA/visitor_token посетителя (issue #275, #290). Лиды из чата создаются
    # LLM-тулзами уже в LlmReplyJob (другой поток, request там недоступен) —
    # это единственная точка, где request жив; job читает снимок и прокидывает
    # в сущности лида.
    def message_metadata(page_ctx)
      {
        page:           page_ctx,
        ip:             request.remote_ip,
        user_agent:     request.user_agent.to_s.first(255).presence,
        visitor_token:  current_visitor_token
      }.compact
    end

    # ScopeGuard short-circuit: write the canned reply right here (no LLM call,
    # no token spend), broadcast it, log the security event for later review.
    def post_static_reply(conv, verdict, original_body)
      reply = ChatMessage.create!(
        conversation: conv,
        role:         :assistant,
        body:         Llm::ScopeGuard::REPLIES[verdict],
        metadata:     { kind: 'scope_guard', verdict: verdict.to_s }
      )

      ConversationChannel.broadcast_to(conv,
        type:    'message',
        message: serialize(reply)
      )

      record_security_event(conv, verdict, original_body)
    end

    def record_security_event(conv, verdict, original_body)
      meta = conv.metadata.is_a?(Hash) ? conv.metadata.dup : {}
      events = (meta['security_events'] || [])
      events << { at: Time.current.iso8601, kind: verdict.to_s, excerpt: original_body.to_s.truncate(200) }
      meta['security_events'] = events.last(50) # keep it bounded
      conv.update_columns(metadata: meta)

      Rails.logger.warn("[ScopeGuard] visitor=#{current_visitor_token} verdict=#{verdict} excerpt=#{original_body.to_s.truncate(120).inspect}") if verdict == :injection
    end

    # Redis sliding-window: count INCR per visitor within the last 60s.
    def rate_limited?
      key = "chat:rate:#{current_visitor_token}"
      count = Sidekiq.redis { |r| r.incr(key) }
      Sidekiq.redis { |r| r.expire(key, 60) } if count == 1
      count.to_i > RATE_LIMIT_PER_MINUTE
    rescue StandardError
      false
    end

    def serialize(m)
      {
        id:         m.id,
        role:       m.role,
        body:       m.body,
        author:     m.author&.short_name,
        created_at: m.created_at.iso8601
      }
    end
  end
end
