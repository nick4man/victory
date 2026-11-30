# frozen_string_literal: true

require 'rails_helper'

# issue #288 — раздел «🗑 Спам»: корзина soft-deleted и спам-помеченных
# лидов с восстановлением (deleted_at снимается, спам-лид переоткрывается
# и возвращается в рабочие выборки).
RSpec.describe Telegram::WorkBot::DashboardSpamTrash do
  let!(:manager) do
    TelegramUser.create!(tg_user_id: 98_802, tg_username: 'oks', first_name: 'Оксана',
                         role: 'manager', is_manager: true, status: 'active', dm_chat_id: 98_802)
  end

  def create_lead(name, deleted: false, spam: false, staff_test: false)
    LeadEvent.create!(lead_ref: create(:inquiry), source: 'site_form',
                      current_stage: spam ? 'closed_lost' : 'new',
                      closed_at: spam ? Time.current : nil,
                      anchor_topic_key: 'dispatcher', tg_chat_id: -1_003_000_000_000,
                      staff_test: staff_test,
                      deleted_at: deleted ? Time.current : nil,
                      metadata: { 'name' => name }.tap do |m|
                        m['spam_marked_by'] = '@oks' if spam
                        m['spam_marked_at'] = Time.current.iso8601 if spam
                      end)
  end

  def callbacks(result)
    result.keyboard[:inline_keyboard].flatten.map { |b| b[:callback_data] }
  end

  describe 'список корзины' do
    it 'показывает soft-deleted и спам-помеченные лиды, рабочие — нет' do
      deleted_lead = create_lead('Удалённый', deleted: true)
      spam_lead = create_lead('Спамный', spam: true)
      create_lead('Рабочий')

      result = described_class.new.call

      expect(result.text).to include('Лидов в корзине: <b>2</b>')
      expect(callbacks(result)).to include("dashboard:spam:restore:#{deleted_lead.id}:1",
                                           "dashboard:spam:restore:#{spam_lead.id}:1")
      expect(result.text + callbacks(result).join).not_to include('Рабочий')
    end

    it 'probe-лиды (staff_test) в корзине не показываются' do
      create_lead('probe', deleted: true, staff_test: true)

      expect(described_class.new.call.text).to include('Лидов в корзине: <b>0</b>')
    end

    it 'пагинация — тем же контрактом dashboard:spam:p:<page>' do
      Array.new(9) { |i| create_lead("Мусор #{i}", deleted: true) }

      first = described_class.new(page: 1).call
      second = described_class.new(page: 2).call

      expect(first.text).to include('страница 1/2')
      expect(callbacks(first)).to include('dashboard:spam:p:2')
      expect(callbacks(first).grep(/\Adashboard:spam:restore:\d+:1\z/).size).to eq(8)
      expect(callbacks(second).grep(/\Adashboard:spam:restore:\d+:2\z/).size).to eq(1)
    end

    # issue #290 — имя лида это user input из публичных форм: при
    # parse_mode HTML произвольная строка с «<» ломала edit_message_text.
    it 'имя лида с HTML-разметкой экранируется в кнопках корзины' do
      lead = create_lead('<i>Спамер</i>', deleted: true)

      result = described_class.new.call

      button = result.keyboard[:inline_keyboard].flatten
                                                  .find { |b| b[:callback_data] == "dashboard:spam:restore:#{lead.id}:1" }
      expect(button[:text]).to include(ERB::Util.html_escape('<i>Спамер</i>'))
      expect(button[:text]).not_to include('<i>Спамер</i>')
    end
  end

  describe 'restore' do
    it 'soft-deleted лид: снимает deleted_at и возвращает в выборки .real' do
      lead = create_lead('Удалённый', deleted: true)
      expect(LeadEvent.real.find_by(id: lead.id)).to be_nil

      result = described_class.new.restore(lead.id, actor: manager, page: 1)

      expect(result.text).to include("Лид ##{lead.id} восстановлен")
      lead.reload
      expect(lead.deleted_at).to be_nil
      expect(LeadEvent.real.find_by(id: lead.id)).to eq(lead)
      expect(LeadEvent.open.find_by(id: lead.id)).to eq(lead)
      expect(lead.metadata['restored_by']).to eq('@oks')
    end

    it 'спам-помеченный лид: переоткрывается (stage new) и возвращается в open-выборки' do
      lead = create_lead('Спамный', spam: true)

      described_class.new.restore(lead.id, actor: manager, page: 1)

      lead.reload
      expect(lead.current_stage).to eq('new')
      expect(lead.closed_at).to be_nil
      expect(lead.metadata['spam_marked_by']).to be_nil
      expect(LeadEvent.open.real.find_by(id: lead.id)).to eq(lead)
    end

    it 'бан контакта при восстановлении лида сохраняется (снимается отдельно)' do
      lead = create_lead('Спамный', spam: true)
      SpamBlockedEntry.block_contact_locally!(email: 'spam@example.com')

      described_class.new.restore(lead.id, actor: manager, page: 1)

      expect(SpamBlockedEntry.contact_blocked?(email: 'spam@example.com')).to be true
    end

    it 'несуществующий лид — вежливый отказ' do
      result = described_class.new.restore(999_999, actor: manager, page: 1)
      expect(result.text).to include('не найден')
    end

    it 'probe-лид не восстанавливается' do
      lead = create_lead('probe', deleted: true, staff_test: true)

      result = described_class.new.restore(lead.id, actor: manager, page: 1)

      expect(result.text).to include('тестовый')
      expect(LeadEvent.unscoped.find(lead.id).deleted_at).to be_present
    end
  end

  # issue #292 (решение #291-Б): восстановление спам-помеченного лида
  # откатывает CRM-тег fc_is_spam (best-effort, по образцу tag_in_crm).
  describe 'откат fc_is_spam в Topnlab' do
    it 'спам-помеченный лид: patch_entity(fc_is_spam: false) и локальное переоткрытие' do
      lead = create_lead('Спамный', spam: true)
      lead.lead_ref.update_column(:crm_id, '4242')
      topnlab = instance_double(Topnlab::Client, patch_entity: true)
      allow(Topnlab::Client).to receive(:new).and_return(topnlab)

      described_class.new.restore(lead.id, actor: manager, page: 1)

      expect(topnlab).to have_received(:patch_entity)
        .with(id: 4242, type: 'order', fields: { fc_is_spam: false })
      expect(lead.reload.current_stage).to eq('new')
    end

    it 'soft-deleted лид без спам-пометки в CRM не ходит' do
      lead = create_lead('Удалённый', deleted: true)

      expect(Topnlab::Client).not_to receive(:new)
      described_class.new.restore(lead.id, actor: manager, page: 1)
    end

    it 'спам-лид без crm_id в CRM не ходит' do
      create_lead('Спамный', spam: true)

      expect(Topnlab::Client).not_to receive(:new)
      described_class.new.restore(LeadEvent.unscoped.last.id, actor: manager, page: 1)
    end

    it 'отказ Topnlab не роняет восстановление: лид возвращён локально + warn в лог' do
      lead = create_lead('Спамный', spam: true)
      lead.lead_ref.update_column(:crm_id, '4242')
      topnlab = instance_double(Topnlab::Client)
      allow(Topnlab::Client).to receive(:new).and_return(topnlab)
      allow(topnlab).to receive(:patch_entity).and_raise(Topnlab::Client::Error, 'CRM 500')
      allow(Rails.logger).to receive(:warn)

      result = described_class.new.restore(lead.id, actor: manager, page: 1)

      expect(result.text).to include("Лид ##{lead.id} восстановлен")
      lead.reload
      expect(lead.current_stage).to eq('new')
      expect(lead.metadata['spam_marked_by']).to be_nil
      expect(Rails.logger).to have_received(:warn).with(/patch_entity\(fc_is_spam: false\) failed/)
    end
  end
end
