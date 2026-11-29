# frozen_string_literal: true

require 'rails_helper'

# issue #288 — раздел «🚫 Блэклист»: локальные записи SpamBlockedEntry
# (source=local) со снятием бана через confirm; фидовые — read-only.
RSpec.describe Telegram::WorkBot::DashboardBlacklist do
  around do |example|
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    example.run
    Rails.cache = original_cache
  end

  let!(:manager) do
    TelegramUser.create!(tg_user_id: 98_803, tg_username: 'oks', first_name: 'Оксана',
                         role: 'manager', is_manager: true, status: 'active', dm_chat_id: 98_803)
  end

  def create_entry(value:, type: :email, source: 'local', status: :blocked)
    SpamBlockedEntry.create!(entry_type: type, value: value, status: status, source: source,
                             blocked_at: status == :blocked ? Time.current : nil)
  end

  def callbacks(result)
    result.keyboard[:inline_keyboard].flatten.map { |b| b[:callback_data] }
  end

  describe 'список' do
    it 'локальные записи — кнопки снятия бана, фидовые — только счётчиком (read-only)' do
      local = create_entry(value: 'spam@example.com')
      create_entry(value: 'evil.example', type: :domain, source: 'hagezi_tif')

      result = described_class.new.call

      expect(result.text).to include('Локальных записей: <b>1</b>')
      expect(result.text).to include('Фидовых (read-only, управляются синком): 1')
      expect(callbacks(result)).to include("dashboard:blacklist:del:#{local.id}:1")
      expect(callbacks(result).grep(/blacklist:del/)).to have_attributes(size: 1)
    end

    it 'пустой блэклист рендерится без ошибок' do
      result = described_class.new.call
      expect(result.text).to include('Локальных записей: <b>0</b>')
    end
  end

  describe 'confirm → remove' do
    it 'confirm показывает запись и кнопки да/отмена' do
      entry = create_entry(value: 'spam@example.com')

      result = described_class.new.confirm_remove(entry.id, 1)

      expect(result.text).to include('Снять бан с записи?').and include('email: spam@example.com')
      expect(callbacks(result)).to eq(["dashboard:blacklist:del:#{entry.id}:1:yes", 'dashboard:blacklist:p:1'])
    end

    it 'remove — soft-delete записи: контакт снова проходит гейт' do
      entry = create_entry(value: 'spam@example.com')
      gate = PublicFormSpamGate.new(form: 'quick_inquiry', honeypot: '', rendered_at: nil,
                                    ip: '198.51.100.9', visitor_token: 'vt-1',
                                    email: 'spam@example.com', require_render_token: false)
      expect(gate.call.reason).to eq('spam_contact')

      result = described_class.new.remove(entry.id, actor: manager, page: 1)

      expect(result.text).to include('Бан снят')
      expect(SpamBlockedEntry.find_by(id: entry.id)).to be_nil
      expect(SpamBlockedEntry.unscoped.find(entry.id).deleted_at).to be_present
      expect(SpamBlockedEntry.contact_blocked?(email: 'spam@example.com')).to be false

      follow_up = PublicFormSpamGate.new(form: 'quick_inquiry', honeypot: '', rendered_at: nil,
                                         ip: '198.51.100.9', visitor_token: 'vt-1',
                                         email: 'spam@example.com', require_render_token: false)
      expect(follow_up.call.spam).to be false
    end

    it 'снятие IP-записи сбрасывает CIDR-кеш' do
      entry = create_entry(value: '203.0.113.0/24', type: :ip)
      Rails.cache.write(SpamBlockedEntry::CIDR_CACHE_KEY, ['203.0.113.0/24'])

      described_class.new.remove(entry.id, actor: manager, page: 1)

      expect(Rails.cache.read(SpamBlockedEntry::CIDR_CACHE_KEY)).to be_nil
      expect(SpamBlockedEntry.ip_blocked?('203.0.113.50')).to be false
    end

    it 'фидовая запись из бота не снимается (read-only)' do
      feed = create_entry(value: 'evil.example', type: :domain, source: 'hagezi_tif')

      confirm = described_class.new.confirm_remove(feed.id, 1)
      expect(confirm.text).to include('read-only')

      result = described_class.new.remove(feed.id, actor: manager, page: 1)
      expect(result.text).to include('read-only')
      expect(SpamBlockedEntry.find_by(id: feed.id)).to eq(feed)
    end

    it 'несуществующая запись — вежливый отказ' do
      expect(described_class.new.remove(999_999, actor: manager, page: 1).text).to include('не найдена')
    end
  end

  # issue #290 — entry.value это user input из публичных форм: при
  # parse_mode HTML произвольная строка с «<» ломала edit_message_text.
  describe 'HTML-эскейпинг значений (issue #290)' do
    it 'entry.value с разметкой экранируется в тексте и кнопках всех экранов' do
      entry = create_entry(value: '<b>x</b>@mail.ru')
      escaped = ERB::Util.html_escape('<b>x</b>@mail.ru')

      results = [
        described_class.new.call,
        described_class.new.confirm_remove(entry.id, 1),
        described_class.new.remove(entry.id, actor: manager, page: 1)
      ]

      results.each do |result|
        payload = result.text + result.keyboard[:inline_keyboard].flatten.map { |b| b[:text] }.join
        expect(payload).not_to include('<b>x</b>@mail.ru')
        expect(payload).to include(escaped)
      end
    end

    it 'длинное значение в кнопке укорачивается до экранирования — без битых сущностей' do
      create_entry(value: "<#{'x' * 100}")

      result = described_class.new.call
      button = result.keyboard[:inline_keyboard].flatten.find { |b| b[:callback_data].include?('blacklist:del') }

      expect(button[:text]).not_to match(/&[a-z]*\z/) # обрезанной сущности нет
      expect(button[:text]).not_to include('<')
    end
  end

  # issue #290 — PII (email/телефон) в info-лог не пишем: type + digest.
  describe 'лог снятия бана без PII (issue #290)' do
    it 'info-лог содержит type+digest и не содержит контакт в открытом виде' do
      entry = create_entry(value: 'spam-contact@mail.ru')
      logged = []
      allow(Rails.logger).to receive(:info) { |message| logged << message }

      described_class.new.remove(entry.id, actor: manager, page: 1)

      line = logged.grep(/DashboardBlacklist/).sole
      expect(line).to include('email:', SpamBlockedEntry.digest_for('spam-contact@mail.ru').first(8),
                              'unblocked by @oks')
      expect(line).not_to include('spam-contact@mail.ru')
    end
  end
end
