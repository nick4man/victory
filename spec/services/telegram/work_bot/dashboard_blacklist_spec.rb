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
end
