# frozen_string_literal: true

class ReviewsController < ApplicationController
  def index
    @reviews   = Review.public_facing.page(params[:page]).per(12)
    @aggregate = AgencyMetricsService.call
    @new_review = Review.new
    set_meta_tags(
      title: 'Отзывы клиентов АН «Виктори»',
      description: 'Реальные отзывы наших клиентов о покупке, продаже и аренде недвижимости в Рязани. Средний рейтинг и истории сделок.'
    )
  end

  def new
    @review = Review.new
    # #261: подписанный timestamp рендера — без него POST дропается гейтом.
    @rendered_at_token = PublicFormSpamGate.rendered_at_token
    set_meta_tags(title: 'Оставить отзыв — АН «Виктори»', robots: 'noindex,follow')
  end

  def create
    result = review_spam_gate.call

    if result.spam
      # #261: молчаливый дроп (образец #255) — бот не должен узнать, что
      # его раскрыли: success-ответ, без записи, без пинга модерации.
      review_spam_gate.record(ua: request.user_agent)
      redirect_to reviews_path, notice: I18n.t('messages.review_accepted')
      return
    end

    @review = Review.new(review_params)
    @review.assign_attributes(
      status:        :pending,
      source:        'own',
      submitted_via: 'web_form',
      ip_address:    request.remote_ip,
      user_agent:    ContactFormSpamGuard.sanitize_user_agent(request.user_agent)
    )

    if @review.save
      # Слот rate limit уже зарезервирован гейтом атомарно в call (блокер 3
      # из ревью #262): счётчик по-прежнему растёт только по сохранённым
      # отзывам — невалидный сабмит освобождает слот в ветке else.
      ReviewModerationNotifier.notify(@review) rescue nil
      redirect_to reviews_path, notice: I18n.t('messages.review_accepted')
    else
      # Маркер идемпотентности и слот rate limit резервируются гейтом
      # атомарно ДО save — иначе гонки двойного клика и параллельного флуда
      # не схлопываются. Платой за это окно владеет только сохранившийся
      # сабмит: невалидный освобождает маркеры, чтобы исправленный повтор
      # не потерялся на все 15 минут, а лимит — не расходовался впустую.
      review_spam_gate.release_submission_markers!
      flash.now[:alert] = 'Не удалось сохранить отзыв. Проверьте поля и попробуйте ещё раз.'
      # Повторная отправка после правки полей должна пройти гейт:
      # перевыпускаем timestamp рендера для отрисованной заново формы.
      @rendered_at_token = PublicFormSpamGate.rendered_at_token
      render :new, status: :unprocessable_entity
    end
  end

  def helpful
    head :ok
  end

  private

  def review_params
    params.require(:review).permit(:author_name, :author_email, :rating, :body, :title, :property_id)
  end

  # Один экземпляр гейта на запрос: call резервирует reason и маркер
  # идемпотентности, а record/release_idempotency_marker! должны видеть
  # то же состояние, а не свежий объект с reason == nil.
  def review_spam_gate
    @review_spam_gate ||= PublicFormSpamGate.new(
      form:          'review',
      honeypot:      params[PublicFormSpamGate::HONEYPOT_PARAM],
      rendered_at:   params[:rendered_at_token],
      ip:            request.remote_ip,
      visitor_token: current_visitor_token,
      # #288: email автора сверяется с блэклистом (бан пометкой спамом).
      email:         params.dig(:review, :author_email)
    )
  end
end
