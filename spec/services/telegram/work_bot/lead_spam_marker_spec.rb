# frozen_string_literal: true

require 'rails_helper'

# issue #288/#290 — пометка лида спамом: closed_lost + бан контакта в
# SpamBlockedEntry (включая visitor_token из чатового интейка) атомарно под
# with_lock; сетевые вызовы (Topnlab CRM, TG delete_message) — после снятия
# DB-блокировки, чтобы таймауты внешних API не держали лок.
RSpec.describe Telegram::WorkBot::LeadSpamMarker do
  let(:acks_deleted) { [] }
  let(:tg_client) do
    client = instance_double(Telegram::Client)
    allow(client).to receive(:delete_message) do |chat_id:, message_id:|
      acks_deleted << { chat_id: chat_id, message_id: message_id }
      true
    end
    client
  end

  let!(:manager) do
    TelegramUser.create!(tg_user_id: 98_804, tg_username: 'oks', first_name: 'Оксана',
                         role: 'manager', is_manager: true, status: 'active', dm_chat_id: 98_804)
  end

  let(:inquiry) { create(:inquiry) }
  let!(:lead) do
    LeadEvent.create!(lead_ref: inquiry, source: 'site_form', current_stage: 'new',
                      anchor_topic_key: 'dispatcher', tg_chat_id: -1_003_779_115_845,
                      anchor_message_id: 900, dispatcher_message_id: 901,
                      metadata: { 'name' => 'Клиент', 'email' => 'client@mail.ru' })
  end

  def mark(lead_record = lead)
    described_class.new(lead: lead_record, actor: manager, client: tg_client).call
  end

  describe 'бан visitor_token end-to-end (issue #290)' do
    # Полный путь критерия приёмки: интейк кладёт visitor_token из payload
    # (signed-cookie чатового посетителя) в metadata лида → пометка спамом
    # банит его записью типа visitor_token.
    it 'интейк с visitor_token в payload → пометка спамом создаёт blocked-запись visitor_token' do
      null_announcer = Class.new do
        def initialize(*); end

        def call
          true
        end
      end
      result = Lead::Intake.call(
        source: 'site_form',
        payload: { name: 'Спамер Чатовый', phone: '79165554433', message: 'куплю срочно',
                   visitor_token: 'vt-chat-abc-123' },
        announcer: null_announcer
      )
      chat_lead = result.lead_event
      expect(chat_lead.metadata['visitor_token']).to eq('vt-chat-abc-123')

      mark_result = mark(chat_lead)

      expect(mark_result.ok).to be true
      entry = SpamBlockedEntry.entry_type_visitor_token.sole
      expect(entry).to be_status_blocked
      expect(entry.source).to eq('local')
      expect(SpamBlockedEntry.contact_blocked?(visitor_token: 'vt-chat-abc-123')).to be true
      expect(chat_lead.reload.metadata['spam_blocked_contacts']).to include('visitor_token:vt-chat-abc-123')
    end

    it 'лид без visitor_token в metadata помечается без записи этого типа' do
      mark

      expect(SpamBlockedEntry.entry_type_visitor_token.count).to eq(0)
      expect(SpamBlockedEntry.entry_type_email.count).to eq(1)
    end
  end

  describe 'сеть вне with_lock (issue #290)' do
    it 'CRM/TG-вызовы выполняются после коммита пометки лида' do
      inquiry.update_column(:crm_id, '4242')
      events = []
      topnlab = instance_double(Topnlab::Client)
      allow(Topnlab::Client).to receive(:new).and_return(topnlab)
      allow(topnlab).to receive(:patch_entity) { events << :crm }
      allow(topnlab).to receive(:set_note) { events << :crm_note }
      allow(tg_client).to receive(:delete_message) { events << :tg }
      allow(lead).to receive(:update!).and_wrap_original do |original, *args|
        events << :mark
        original.call(*args)
      end

      result = mark

      expect(result.ok).to be true
      # Пометка коммитится первой: таймаут Topnlab/TG больше не держит
      # DB-блокировку (при старом порядке сеть шла до update!).
      expect(events.first).to eq(:mark)
      expect(events).to include(:crm, :crm_note, :tg)
    end

    it 'повторный вызов — already=true без повторной сети и дублей в блэклисте' do
      first = mark
      expect(first.ok).to be true
      expect(first.already).to be false
      acks_deleted.clear

      second = mark

      expect(second.ok).to be false
      expect(second.already).to be true
      expect(second.blocked_contacts).to eq([])
      expect(acks_deleted).to be_empty
      expect(SpamBlockedEntry.where(source: 'local').count).to eq(1)
      expect(lead.reload.current_stage).to eq('closed_lost')
    end

    it 'падение TG при удалении якорей не срывает результат — пометка уже закоммичена' do
      allow(tg_client).to receive(:delete_message).and_raise(Telegram::Client::Error, 'message not found')

      result = mark

      expect(result.ok).to be true
      expect(lead.reload.current_stage).to eq('closed_lost')
      expect(SpamBlockedEntry.entry_type_email.count).to eq(1)
    end
  end
end
