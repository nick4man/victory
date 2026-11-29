# frozen_string_literal: true

# == Schema Information
#
# Table name: inquiries
#
#  id                     :bigint           not null, primary key
#  user_id                :bigint
#  property_id            :bigint
#  agent_id               :bigint
#  inquiry_type           :integer          default("viewing"), not null
#  status                 :integer          default("new"), not null
#  name                   :string           not null
#  phone                  :string           not null
#  email                  :string
#  message                :text
#  comment                :text
#  preferred_date         :datetime
#  preferred_time         :string
#  scheduled_at           :datetime
#  completed_at           :datetime
#  metadata               :jsonb
#  source                 :string
#  utm_source             :string
#  utm_medium             :string
#  utm_campaign           :string
#  referrer_url           :string
#  ip_address             :string
#  user_agent             :string
#  processed_at           :datetime
#  cancelled_at           :datetime
#  cancellation_reason    :string
#  crm_id                 :string
#  synced_to_crm_at       :datetime
#  priority               :integer          default(0)
#  notifications_sent     :boolean          default(false)
#  last_notification_at   :datetime
#  created_at             :datetime         not null
#  updated_at             :datetime         not null
#

class Inquiry < ApplicationRecord
  include AASM

  # ============================================
  # ASSOCIATIONS
  # ============================================
  belongs_to :user, optional: true, counter_cache: true
  belongs_to :property, optional: true, counter_cache: true
  belongs_to :agent, class_name: 'User', optional: true
  # Phase 2 MLS/YRL: client interested в чужом объекте (показывается через
  # /external-listings/:id). Используется в Phase 3 для auto-create Referral.
  belongs_to :external_listing, optional: true
  # Phase 3: auto-created при Inquiry с external_listing_id через
  # Referrals::AutoCreator (after_commit hook).
  has_one :referral, dependent: :destroy

  has_many :messages, dependent: :nullify
  # NOTE: `has_many :activities, as: :trackable` removed — Activity model
  # never existed (orphaned polymorphic association с initial scaffold).
  # No callers in app/. If activity-log нужен в будущем — добавлять
  # Topnlab::ActivityLogFetcher pattern (existing).

  # ============================================
  # ENUMS
  # ============================================
  enum :inquiry_type, {
    viewing: 0,           # Запрос на просмотр
    consultation: 1,      # Консультация
    mortgage: 2,          # Ипотека
    evaluation: 3,        # Оценка недвижимости
    callback: 4,          # Обратный звонок
    quick_inquiry: 5,     # Быстрая заявка
    contact_agent: 6      # Связаться с агентом
  }, prefix: true

  enum :status, {
    new: 0,              # Новая
    contacted: 1,        # Связались
    in_progress: 2,      # В работе
    scheduled: 3,        # Запланирована
    completed: 4,        # Завершена
    cancelled: 5,        # Отменена
    spam: 6              # Спам
  }, prefix: true

  enum :priority, {
    normal: 0,
    high: 1,
    urgent: 2
  }, prefix: true

  # ============================================
  # VALIDATIONS
  # ============================================
  validates :name, presence: true, length: { minimum: 2, maximum: 100 }
  # Phase 4D — TG-DM intake может прийти БЕЗ phone (клиент только начал
  # диалог). Phase 4E — crm_webhook source хранит только masked phone (PII
  # stays в Topnlab). Phone qualification — отдельный шаг. Site-формы и
  # manual продолжают требовать phone.
  PHONE_OPTIONAL_SOURCES = %w[tg_dm crm_webhook].freeze
  validates :phone, presence: true, unless: -> { PHONE_OPTIONAL_SOURCES.include?(source) }
  validates :email, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_blank: true
  validates :inquiry_type, presence: true
  validates :status, presence: true
  validates :message, length: { maximum: 2000 }, allow_blank: true

  validate :phone_format
  validate :preferred_date_in_future, if: :preferred_date?
  validate :property_or_message_required

  # ============================================
  # CALLBACKS
  # ============================================
  before_validation :normalize_phone
  before_validation :set_default_source, on: :create
  # Phase 16 — auto-tag staff/test submissions без UX friction.
  before_validation :detect_staff_test_submission, on: :create
  after_create :assign_to_agent
  after_create :send_notifications
  after_create_commit :push_to_work_bot
  # Phase 3 MLS/YRL — если Inquiry на чужой объект, заводим pending
  # Referral для commission tracking. Service сам решает что делать
  # если PartnerAgency не найдена (логирует, не падает).
  after_create_commit :auto_create_referral
  after_update :notify_status_change, if: :saved_change_to_status?

  # ============================================
  # SCOPES
  # ============================================
  scope :recent, -> { order(created_at: :desc) }
  scope :active, -> { where(status: [:new, :contacted, :in_progress, :scheduled]) }
  scope :pending, -> { where(status: :new) }
  scope :archived, -> { where(status: [:completed, :cancelled]) }
  scope :by_type, ->(type) { where(inquiry_type: type) if type.present? }
  scope :by_status, ->(status) { where(status: status) if status.present? }
  scope :for_property, ->(property_id) { where(property_id: property_id) if property_id.present? }
  scope :for_user, ->(user_id) { where(user_id: user_id) if user_id.present? }
  scope :unassigned, -> { where(agent_id: nil) }
  scope :today, -> { where('created_at >= ?', Time.current.beginning_of_day) }
  scope :this_week, -> { where('created_at >= ?', Time.current.beginning_of_week) }
  scope :this_month, -> { where('created_at >= ?', Time.current.beginning_of_month) }
  scope :high_priority, -> { where(priority: [:high, :urgent]) }

  # ============================================
  # STATE MACHINE (AASM)
  # ============================================
  aasm column: :status, enum: true do
    state :new, initial: true
    state :contacted
    state :in_progress
    state :scheduled
    state :completed
    state :cancelled
    state :spam

    event :contact do
      transitions from: :new, to: :contacted
      after do
        update(processed_at: Time.current)
      end
    end

    event :start_processing do
      transitions from: [:new, :contacted], to: :in_progress
      after do
        update(processed_at: Time.current)
      end
    end

    event :schedule do
      transitions from: [:new, :contacted, :in_progress], to: :scheduled
      after do
        update(processed_at: Time.current)
      end
    end

    event :complete do
      transitions from: [:contacted, :in_progress, :scheduled], to: :completed
      after do
        update(completed_at: Time.current)
      end
    end

    event :cancel do
      transitions from: [:new, :contacted, :in_progress, :scheduled], to: :cancelled
      after do
        update(cancelled_at: Time.current)
      end
    end

    event :mark_as_spam do
      transitions from: :new, to: :spam
    end
  end

  # ============================================
  # CLASS METHODS
  # ============================================
  def self.ransackable_attributes(auth_object = nil)
    %w[name email phone status inquiry_type created_at property_id user_id agent_id]
  end

  def self.ransackable_associations(auth_object = nil)
    %w[user property agent]
  end

  def self.statistics(period = :all)
    scope = period == :all ? all : send(period)
    
    {
      total: scope.count,
      by_type: scope.group(:inquiry_type).count,
      by_status: scope.group(:status).count,
      conversion_rate: calculate_conversion_rate(scope),
      avg_response_time: calculate_avg_response_time(scope)
    }
  end

  def self.calculate_conversion_rate(scope = all)
    total = scope.count
    return 0 if total.zero?
    
    completed = scope.completed.count
    (completed.to_f / total * 100).round(2)
  end

  def self.calculate_avg_response_time(scope = all)
    times = scope.where.not(processed_at: nil)
                 .pluck(:created_at, :processed_at)
                 .map { |created, processed| (processed - created).to_i }
    
    return 0 if times.empty?
    (times.sum / times.size / 60.0).round(2) # в минутах
  end

  # ============================================
  # INSTANCE METHODS
  # ============================================

  # Display helpers
  def full_contact_info
    parts = [name]
    parts << email if email.present?
    parts << formatted_phone
    parts.join(' | ')
  end

  def formatted_phone
    return phone unless phone.present?
    # Format: +7 (XXX) XXX-XX-XX
    phone.gsub(/(\d{1})(\d{3})(\d{3})(\d{2})(\d{2})/, '+\1 (\2) \3-\4-\5')
  end

  def type_label
    I18n.t("activerecord.attributes.inquiry.inquiry_types.#{inquiry_type}")
  end

  def status_label
    I18n.t("activerecord.attributes.inquiry.statuses.#{status}")
  end

  def status_badge_class
    {
      'new' => 'badge-primary',
      'contacted' => 'badge-info',
      'in_progress' => 'badge-warning',
      'scheduled' => 'badge-success',
      'completed' => 'badge-success',
      'cancelled' => 'badge-secondary',
      'spam' => 'badge-danger'
    }[status] || 'badge-secondary'
  end

  def priority_badge_class
    {
      'normal' => 'badge-secondary',
      'high' => 'badge-warning',
      'urgent' => 'badge-danger'
    }[priority] || 'badge-secondary'
  end

  # Timing
  def response_time_minutes
    return nil unless processed_at
    ((processed_at - created_at) / 60).round(2)
  end

  def overdue?
    return false if status_completed? || status_cancelled?
    created_at < 24.hours.ago && status_new?
  end

  def scheduled_soon?
    return false unless scheduled_at
    scheduled_at.between?(Time.current, 24.hours.from_now)
  end

  # Agent assignment
  def assign_to!(agent_user)
    return false unless agent_user.agent? || agent_user.admin?
    update(agent: agent_user)
  end

  def unassign!
    update(agent: nil)
  end

  # Processing
  def mark_processed!
    update(processed_at: Time.current) unless processed_at
  end

  def cancel_with_reason!(reason)
    update(cancellation_reason: reason)
    cancel!
  end

  # Metadata helpers
  def set_metadata(key, value)
    self.metadata ||= {}
    self.metadata[key.to_s] = value
    save
  end

  def get_metadata(key)
    metadata&.dig(key.to_s)
  end

  # Тестовый прогон чат-бота (issue #214, см. ChatTools::QualifyLead):
  # metadata['test']=true — лид не синкается в CRM и публикуется в тестовый
  # TG-чат (ENV['TELEGRAM_TEST_CHAT_ID']), а не в ДИСПЕТЧЕРСКУЮ.
  def test?
    get_metadata('test') == true
  end

  # Карантин первого контакта (issue #286, Lead::FirstContactQuarantine):
  # лид с нового IP и негативной классификацией создан с меткой quarantine —
  # карточка в ДИСПЕТЧЕРСКУЮ не публикуется до ручной разборки.
  def quarantined?
    meta = metadata.is_a?(Hash) ? metadata : {}
    meta['quarantine'] == true || meta[:quarantine] == true
  end

  # Source tracking
  def from_mobile?
    source == 'mobile' || user_agent&.match?(/Mobile|Android|iPhone/i)
  end

  def has_utm_params?
    utm_source.present? || utm_medium.present? || utm_campaign.present?
  end

  def utm_string
    return unless has_utm_params?
    
    params = []
    params << "utm_source=#{utm_source}" if utm_source.present?
    params << "utm_medium=#{utm_medium}" if utm_medium.present?
    params << "utm_campaign=#{utm_campaign}" if utm_campaign.present?
    params.join('&')
  end

  # Notifications
  def notify_admins!
    return if notifications_sent?
    
    # AdminNotificationJob.perform_later(id)
    update(notifications_sent: true, last_notification_at: Time.current)
  end

  def notify_user_of_status_change!
    return unless user
    
    # UserNotificationJob.perform_later(id, 'status_changed')
  end

  # Property related
  def property_title
    property&.title || 'Общая заявка'
  end

  def property_url
    return unless property
    Rails.application.routes.url_helpers.property_url(property)
  end

  # Agent related
  def agent_name
    agent&.full_name || 'Не назначен'
  end

  # Timeline
  def timeline_events
    events = []
    
    events << { 
      time: created_at, 
      event: 'created', 
      description: 'Заявка создана' 
    }
    
    if processed_at
      events << { 
        time: processed_at, 
        event: 'processed', 
        description: 'Заявка обработана' 
      }
    end
    
    if scheduled_at
      events << { 
        time: scheduled_at, 
        event: 'scheduled', 
        description: 'Назначена встреча' 
      }
    end
    
    if completed_at
      events << { 
        time: completed_at, 
        event: 'completed', 
        description: 'Заявка завершена' 
      }
    end
    
    if cancelled_at
      events << { 
        time: cancelled_at, 
        event: 'cancelled', 
        description: "Заявка отменена#{cancellation_reason.present? ? ": #{cancellation_reason}" : ''}" 
      }
    end
    
    events.sort_by { |e| e[:time] }
  end

  private

  # Phase 3: auto-create Referral если Inquiry на чужой объект.
  # Service-level — Inquiry не должен знать business logic matching
  # ExternalListing → PartnerAgency. Failure isolation: не ломаем
  # save flow если service падает.
  def auto_create_referral
    return if external_listing_id.blank?
    Referrals::AutoCreator.call(self)
  rescue StandardError => e
    Rails.logger.warn("[Inquiry##{id}] auto_create_referral failed: #{e.class}: #{e.message.truncate(200)}")
    Sentry.capture_exception(e, extra: { inquiry_id: id, external_listing_id: external_listing_id }) if defined?(Sentry)
  end

  # Callbacks
  def normalize_phone
    return unless phone.present?
    self.phone = phone.gsub(/\D/, '')
  end

  def set_default_source
    self.source ||= 'web'
  end

  # Phase 16 — auto-tag staff/test submissions через эвристики (StaffSubmissionDetector).
  # Без UX friction: real клиент submit'ит как обычно, staff/test markers получают
  # staff_test=true → KPI / dashboard фильтруют по умолчанию.
  def detect_staff_test_submission
    return if staff_test # уже выставлен (admin override / factory)

    # probe-прогон чат-бота (issue #214): metadata['test'] → тот же
    # изоляционный класс, что staff_test (KPI/dashboard фильтруют по умолчанию).
    if metadata.is_a?(Hash) && metadata['test'] == true
      self.staff_test = true
      self.staff_test_matched_by = StaffSubmissionDetector::TEST_MODE_MATCHED_BY
      return
    end

    result = StaffSubmissionDetector.detect(
      email: email,
      phone: phone,
      name: name,
      tg_user_id: client_tg_user_id # Phase 4D — set когда intake идёт из TG DM
    )
    self.staff_test = result.staff_test
    self.staff_test_matched_by = result.matched_by
  end

  def assign_to_agent
    return if agent.present?
    # Тест-прогон чат-бота (issue #214): тестовый лид не назначается боевому
    # агенту — иначе round-robin «съедает» агента и портит его статистику.
    return if test?

    # Simple round-robin assignment to available agents
    available_agents = User.agents.active.order('RANDOM()').limit(1)
    self.agent = available_agents.first if available_agents.any?
  end

  def send_notifications
    # Тест-прогон чат-бота (issue #214): email менеджерам о тестовом лиде
    # не шлём — карточка уже ушла в тестовый TG-чат.
    return if test?

    notify_admins!
    InquiryNotificationJob.perform_later(id) if defined?(InquiryNotificationJob)
  end

  # Публикуем карточку нового лида в Telegram-бот АН.
  # Не блокирует пользователя (после commit, в фоне через перформ-later когда подключим Sidekiq).
  # Если интегра отключена (ENV) или ошибка — мы её не пробрасываем; сайт работает.
  def push_to_work_bot
    return if ENV['TG_WORK_BOT_DISABLED'] == 'true'
    return if Thread.current[:skip_workbot_push] == true  # рекурсия из Lead::Intake::SiteSource#fallback_inquiry
    # Карантин первого контакта (issue #286): лид сохранён с меткой для
    # ручной разборки, но карточка в ДИСПЕТЧЕРСКУЮ (и дальше в CRM) не уходит.
    return if quarantined?
    source = case inquiry_type
             when 'evaluation' then 'site_valuation'
             when 'mortgage'   then 'site_mortgage'
             else                   'site_form'
             end
    # Chat-flow leads (см. ChatTools::QualifyLead) кладут extra metadata —
    # forward'им в payload чтобы LeadAnnouncer мог отрисовать service-badge
    # и SiteSource'у привязать lead_ref к PropertyValuation.
    chat_meta = metadata.is_a?(Hash) ? metadata : {}
    service_type = chat_meta['service_type'].presence || chat_meta[:service_type].presence
    valuation_token = chat_meta['property_valuation_token'].presence ||
                      chat_meta[:property_valuation_token].presence
    valuation_id = (PropertyValuation.find_by(token: valuation_token)&.id if valuation_token)
    # Тест-флаг (issue #214) едет в SiteSource → metadata LeadEvent →
    # LeadAnnouncer уводит карточку в тестовый чат, а не в ДИСПЕТЧЕРСКУЮ.
    test_flag = chat_meta['test'] == true || chat_meta[:test] == true
    # Signed-cookie посетителя из чатового прогона (issue #290) — SiteSource
    # положит его в metadata лида для бана при пометке спамом.
    visitor_token = chat_meta['visitor_token'].presence || chat_meta[:visitor_token].presence

    Lead::Intake.call(
      source: source,
      payload: {
        name:          name,
        phone:         phone,
        email:         email,
        message:       message,
        summary:       message.presence || comment,
        priority:      priority,             # для LeadAnnouncer badge (high/urgent)
        service_type:  service_type,         # для service-badge (express/cma/...)
        test:          test_flag,            # тест-прогон чат-бота → тестовый чат
        visitor_token: visitor_token,        # signed-cookie → бан при спам-пометке
        property_id:   property_id,
        inquiry_id:    id,
        valuation_id:  valuation_id,         # → SiteSource привяжет lead_ref к PropertyValuation
        origin:        referrer_url,
        utm:           { source: utm_source, medium: utm_medium, campaign: utm_campaign }.compact_blank
      }.compact
    )
  rescue StandardError => e
    Rails.logger.error("[Inquiry#push_to_work_bot] inquiry=#{id} #{e.class}: #{e.message}")
  end

  def notify_status_change
    notify_user_of_status_change! if user.present?
    broadcast_cabinet_status_change
  end

  # A7 Phase 2: real-time push в /cabinet через CabinetChannel. Адресат —
  # либо linked User (user_id), либо matched-by-email/phone (cabinet lookup).
  # Fail-safe: ошибка broadcast'а не должна ломать main save flow.
  def broadcast_cabinet_status_change
    target_user = user || User.where(active: true).find_by('LOWER(email) = ?', email.to_s.downcase)
    return if target_user.nil?

    CabinetChannel.broadcast_to(target_user, {
      type:        'inquiry_status_changed',
      inquiry_id:  id,
      status:      status,
      priority:    priority,
      status_label: status_label,
      updated_at:  updated_at.iso8601
    })
  rescue StandardError => e
    Rails.logger.warn("[Inquiry##{id}] CabinetChannel broadcast failed: #{e.class} #{e.message}")
  end

  # Validations
  def phone_format
    return unless phone.present?
    # Phase 4E — masked phone из CRM ('+7 999 ***-**-67') legitimately
    # содержит < 10 digits. Skip format check для sources которые могут
    # legitimately иметь masked phone.
    return if PHONE_OPTIONAL_SOURCES.include?(source)

    cleaned = phone.gsub(/\D/, '')
    unless cleaned.match?(/\A\d{10,11}\z/)
      errors.add(:phone, 'должен содержать 10-11 цифр')
    end
  end

  def preferred_date_in_future
    if preferred_date < Time.current
      errors.add(:preferred_date, 'должна быть в будущем')
    end
  end

  def property_or_message_required
    # Mortgage inquiries carry program details in metadata, not a property
    # FK — exempt them from the property-or-message rule so /services/mortgage
    # applications validate cleanly.
    return if inquiry_type == 'mortgage'
    # `/lead +79001234567 Анна` — руководитель заводит лид из TG-чата по одному
    # телефону; суть запроса выясняют уже в работе. Без исключения такой лид
    # отбивался валидацией, хотя команда формат «только телефон» обещает.
    return if source == 'tg_manual'

    if property_id.blank? && message.blank?
      errors.add(:base, 'Необходимо указать объект недвижимости или сообщение')
    end
  end
end