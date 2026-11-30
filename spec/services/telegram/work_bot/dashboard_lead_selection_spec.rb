# frozen_string_literal: true

require 'rails_helper'

# issue #288 — массовый выбор лидов в дашборде: toggle/«все на странице»,
# один confirm-экран, «удалить выбранных» (soft-delete + удаление якорных
# сообщений) и «пометить спамом» (LeadSpamMarker: closed_lost + бан контакта).
RSpec.describe Telegram::WorkBot::DashboardLeadSelection do
  around do |example|
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    example.run
    Rails.cache = original_cache
  end

  let!(:manager) do
    TelegramUser.create!(tg_user_id: 98_801, tg_username: 'oks', first_name: 'Оксана',
                         role: 'manager', is_manager: true, status: 'active', dm_chat_id: 98_801)
  end

  let(:deleted) { [] }
  let(:tg_client) do
    client = instance_double(Telegram::Client)
    allow(client).to receive(:delete_message) do |chat_id:, message_id:|
      deleted << { chat_id: chat_id, message_id: message_id }
      true
    end
    client
  end

  def create_lead(idx, metadata: {})
    LeadEvent.create!(lead_ref: create(:inquiry), source: 'site_form', current_stage: 'new',
                      anchor_topic_key: 'dispatcher', tg_chat_id: -1_003_000_000_000,
                      anchor_message_id: 10_000 + idx, dispatcher_message_id: 20_000 + idx,
                      metadata: { 'name' => "Клиент #{idx}" }.merge(metadata))
  end

  def selection
    described_class.new(tg_user: manager, client: tg_client)
  end

  def callbacks(result)
    result.keyboard[:inline_keyboard].flatten.map { |b| b[:callback_data] }
  end

  describe 'рендер страницы выбора' do
    let!(:leads) { Array.new(10) { |i| create_lead(i) } }

    it 'строки — toggle-кнопки с ⬜, футер — все/снять/отмена/навигация' do
      result = selection.render(1)

      expect(result.text).to include('Выбор лидов').and include('Отмечено: <b>0</b>')
      expect(callbacks(result).grep(/\Adashboard:leadsel:t:\d+:1\z/).size).to eq(8)
      expect(callbacks(result)).to include('dashboard:leadsel:all:1', 'dashboard:leadsel:none:1',
                                           'dashboard:leads:p:1', 'dashboard:leadsel:p:2')
      # без выбранных — кнопок операций нет
      expect(callbacks(result).grep(/leadsel:(del|spam)/)).to be_empty
    end

    it 'staff_test и закрытые лиды в выбор не попадают' do
      LeadEvent.create!(lead_ref: create(:inquiry), source: 'site_form', current_stage: 'new',
                        anchor_topic_key: 'dispatcher', tg_chat_id: -1_003_000_000_000, staff_test: true)
      create_lead(99).update!(current_stage: 'closed_won', closed_at: Time.current)

      result = selection.render(1)
      expect(result.text).to include('страница 1/2') # 10 открытых боевых, страница 2 существует
      expect(callbacks(result).grep(/\Adashboard:leadsel:t:\d+:1\z/).size).to eq(8)
    end
  end

  describe 'toggle / all / none' do
    let!(:leads) { Array.new(3) { |i| create_lead(i) } }

    it 'toggle добавляет и снимает лид, перерендеривая ту же страницу' do
      result = selection.toggle(leads[0].id, page: 1)
      expect(selection.selected_ids).to eq([leads[0].id])
      expect(result.text).to include('Отмечено: <b>1</b>')
      expect(callbacks(result)).to include("dashboard:leadsel:t:#{leads[0].id}:1")
      expect(result.keyboard[:inline_keyboard].flatten.find { |b| b[:callback_data] == "dashboard:leadsel:t:#{leads[0].id}:1" }[:text]).to start_with('✅')

      selection.toggle(leads[0].id, page: 1)
      expect(selection.selected_ids).to be_empty
    end

    it 'all выбирает всю страницу, none снимает выбор' do
      selection.select_page(1)
      expect(selection.selected_ids.sort).to eq(leads.map(&:id).sort)

      selection.clear(1)
      expect(selection.selected_ids).to be_empty
    end

    it 'с выбранными лидами в футере появляются операции с счётчиком' do
      selection.toggle(leads[0].id, page: 1)
      result = selection.render(1)

      expect(callbacks(result)).to include('dashboard:leadsel:del:1', 'dashboard:leadsel:spam:1')
      texts = result.keyboard[:inline_keyboard].flatten.map { |b| b[:text] }
      expect(texts).to include('🗑 Удалить (1)', '🚫 Спам (1)')
    end

    # issue #290 — имя лида это user input из публичных форм: при
    # parse_mode HTML произвольная строка с «<» ломала edit_message_text.
    it 'имя лида с HTML-разметкой экранируется в кнопках выбора' do
      lead = create_lead(7, metadata: { 'name' => '<b>Иван</b>' })

      result = selection.render(1)

      button = result.keyboard[:inline_keyboard].flatten
                                                  .find { |b| b[:callback_data] == "dashboard:leadsel:t:#{lead.id}:1" }
      expect(button[:text]).to include(ERB::Util.html_escape('<b>Иван</b>'))
      expect(button[:text]).not_to include('<b>Иван</b>')
    end
  end

  describe 'confirm-экран' do
    let!(:leads) { Array.new(2) { |i| create_lead(i) } }

    it 'один confirm на удаление: вопрос + следствие + да/отмена' do
      selection.select_page(1)
      result = selection.confirm('del', 1)

      expect(result.text).to include('Удалить выбранные лиды (2)?').and include('soft-delete')
      expect(callbacks(result)).to eq(['dashboard:leadsel:del:1:yes', 'dashboard:leadsel:p:1'])
    end

    it 'confirm спама предупреждает про блэклист контактов' do
      selection.select_page(1)
      result = selection.confirm('spam', 1)

      expect(result.text).to include('Пометить выбранные лиды спамом (2)?').and include('блэклист')
      expect(callbacks(result)).to eq(['dashboard:leadsel:spam:1:yes', 'dashboard:leadsel:p:1'])
    end

    it 'пустой выбор — предупреждение без confirm' do
      result = selection.confirm('del', 1)
      expect(result.text).to include('Ничего не выбрано')
    end
  end

  describe 'perform_delete — массовое удаление' do
    let!(:leads) { Array.new(3) { |i| create_lead(i) } }

    it 'все выбранные soft-deleted, якорные сообщения удалены, выбор очищен' do
      selection.select_page(1)
      result = selection.perform_delete(actor: manager, page: 1)

      expect(result.text).to include('Удалено лидов: 3')
      leads.each do |lead|
        expect(LeadEvent.find_by(id: lead.id)).to be_nil # default_scope скрывает
        expect(LeadEvent.unscoped.find(lead.id).deleted_at).to be_present
        expect(LeadEvent.unscoped.find(lead.id).metadata['deleted_by']).to eq('@oks')
      end
      expect(deleted.map { |d| d[:message_id] }).to contain_exactly(10_000, 20_000, 10_001, 20_001, 10_002, 20_002)
      expect(selection.selected_ids).to be_empty
    end

    it 'не выбранные лиды не трогает' do
      other = create_lead(50)
      selection.toggle(leads[0].id, page: 1)
      selection.perform_delete(actor: manager, page: 1)

      expect(LeadEvent.find_by(id: other.id)).to eq(other)
      expect(deleted.map { |d| d[:message_id] }).to contain_exactly(10_000, 20_000)
    end

    it 'уже удалённый параллельно лид пропускается без ошибки' do
      leads[1].update!(deleted_at: Time.current)
      selection.select_page(1)
      result = selection.perform_delete(actor: manager, page: 1)

      expect(result.text).to include('Удалено лидов: 2')
    end
  end

  describe 'perform_spam — массовая пометка спамом' do
    # NB: email не на example.com/test-домене — иначе StaffSubmissionDetector
    # пометит лид staff_test при создании, и он выпадет из .real-выборки.
    let!(:leads) do
      Array.new(2) do |i|
        create_lead(i, metadata: { 'email' => "spammer#{i}@mail.ru", 'phone' => "7916999887#{i}" })
      end
    end

    it 'лиды closed_lost, якоря удалены, контакты в блэклисте (source=local)' do
      selection.select_page(1)
      result = selection.perform_spam(actor: manager, page: 1)

      expect(result.text).to include('Помечено спамом: 2')
      leads.each do |lead|
        expect(lead.reload.current_stage).to eq('closed_lost')
        expect(lead.metadata['spam_marked_by']).to eq('@oks')
      end
      expect(SpamBlockedEntry.where(source: 'local', status: 'blocked').map(&:entry_type))
        .to contain_exactly('email', 'phone', 'email', 'phone')
      expect(SpamBlockedEntry.contact_blocked?(email: 'spammer0@mail.ru')).to be true
      expect(deleted.map { |d| d[:message_id] }).to contain_exactly(10_000, 20_000, 10_001, 20_001)
      expect(selection.selected_ids).to be_empty
    end

    it 'уже помеченный ранее лид не попадает в выборку и не дублирует бан' do
      Telegram::WorkBot::LeadSpamMarker.new(lead: leads[0], actor: manager, client: tg_client).call
      selection.select_page(1)
      result = selection.perform_spam(actor: manager, page: 1)

      # leads[0] уже closed_lost — open-scope выбора его не видит: помечен только leads[1].
      expect(result.text).to include('Помечено спамом: 1')
      expect(SpamBlockedEntry.entry_type_email.count).to eq(2)
    end
  end
end
