# frozen_string_literal: true

require 'rails_helper'

RSpec.describe SpamBlockedEntry do
  it { is_expected.to define_enum_for(:entry_type).with_values(domain: 'domain', url: 'url', ip: 'ip', email: 'email', phone: 'phone', visitor_token: 'visitor_token').with_prefix.backed_by_column_of_type(:string) }
  it { is_expected.to define_enum_for(:status).with_values(suspect: 'suspect', blocked: 'blocked').with_prefix.backed_by_column_of_type(:string) }

  it 'soft-delete: default_scope скрывает удалённые, unscoped отдаёт' do
    entry = described_class.create!(entry_type: :domain, value: 'spam-example.com', status: :blocked, source: 'local')
    entry.update!(deleted_at: Time.current)

    expect(described_class.find_by(value: 'spam-example.com')).to be_nil
    expect(described_class.unscoped.find_by(value: 'spam-example.com')).to eq(entry)
  end

  it 'value_digest (SHA-256) выставляется валидацией, в т.ч. для ключей >3 КБ' do
    long_value = "long-key.example/#{'a' * 3_200}"
    entry = described_class.create!(entry_type: :url, value: long_value, status: :blocked, source: 'phishing_links')

    expect(entry.value_digest).to eq(described_class.digest_for(long_value))
    # дайджест — единый ключ поиска: находим ту же запись без сканирования value
    expect(described_class.find_by(entry_type: :url, value_digest: described_class.digest_for(long_value)))
      .to eq(entry)
  end

  describe '.find_block_for' do
    it 'уровень полного URL приоритетнее доменного' do
      described_class.create!(entry_type: :url, value: 't.me/spam_channel', status: :blocked, source: 'local')
      described_class.create!(entry_type: :domain, value: 't.me', status: :suspect, source: 'local')

      expect(described_class.find_block_for(host: 't.me', path: '/spam_channel')&.value).to eq('t.me/spam_channel')
    end

    it 'доменный blocked ловит любой путь' do
      described_class.create!(entry_type: :domain, value: 'botmasterru.com', status: :blocked, source: 'local')

      expect(described_class.find_block_for(host: 'botmasterru.com', path: '/product52284')).to be_status_blocked
    end

    it 'suspect-URL не маскирует blocked-домен' do
      described_class.create!(entry_type: :url, value: 'evil.example/page', status: :suspect, source: 'local')
      described_class.create!(entry_type: :domain, value: 'evil.example', status: :blocked, source: 'local')

      expect(described_class.find_block_for(host: 'evil.example', path: '/page')).to be_status_blocked
    end

    it 'allowlist снимает только доменный блок (рекомендованный в runbook разблок)' do
      described_class.create!(entry_type: :domain, value: 'popular.example', status: :blocked, source: 'phishing_domains')
      SpamAllowlistEntry.create!(domain: 'popular.example')

      expect(described_class.find_block_for(host: 'popular.example', path: nil)).to be_nil
    end

    it 'blocked URL на allowlist-домене бьёт — путь точнее белого корня' do
      SpamAllowlistEntry.create!(domain: 'popular.example')
      described_class.create!(entry_type: :url, value: 'popular.example/bad', status: :blocked, source: 'phishing_links')

      expect(described_class.find_block_for(host: 'popular.example', path: '/bad')).to be_status_blocked
    end

    it 'suspect тоже возвращается (для подсчёта hits)' do
      entry = described_class.create!(entry_type: :domain, value: 'fishy.example', status: :suspect, source: 'local')

      expect(described_class.find_block_for(host: 'fishy.example', path: '/x')).to eq(entry)
    end

    it 'nil, когда записей нет' do
      expect(described_class.find_block_for(host: 'clean.example', path: nil)).to be_nil
    end
  end

  describe '.record_hit!' do
    it 'инкрементирует hits и ведёт last_hit_at' do
      entry = described_class.create!(entry_type: :domain, value: 'fishy.example', status: :suspect, source: 'local')

      described_class.record_hit!(entry, ip: '198.51.100.10', visitor_token: 'visitor-a')

      expect(entry.reload.hits).to eq(1)
      expect(entry.last_hit_at).to be_present
    end

    it 'кворум: 3 разных IP за окно → автопереход в blocked' do
      entry = described_class.create!(entry_type: :domain, value: 'fishy.example', status: :suspect, source: 'local')

      described_class.record_hit!(entry, ip: '198.51.100.10', visitor_token: 'v-a')
      described_class.record_hit!(entry, ip: '198.51.100.11', visitor_token: 'v-b')
      expect(entry.reload).to be_status_suspect

      described_class.record_hit!(entry, ip: '198.51.100.12', visitor_token: 'v-c')
      expect(entry.reload).to be_status_blocked
      expect(entry.blocked_at).to be_present
    end

    it 'один IP с разными visitor_token не даёт кворум (cookie сбрасывается одним кликом)' do
      entry = described_class.create!(entry_type: :domain, value: 'fishy.example', status: :suspect, source: 'local')

      described_class.record_hit!(entry, ip: '198.51.100.10', visitor_token: 'v-a')
      described_class.record_hit!(entry, ip: '198.51.100.10', visitor_token: 'v-b')
      described_class.record_hit!(entry, ip: '198.51.100.10', visitor_token: 'v-c')

      expect(entry.reload).to be_status_suspect
      expect(entry.hit_tokens.map { |t| t['ip'] }.uniq.size).to eq(1)
    end

    it 'повторный hit с тем же IP+token не раздувает кворум' do
      entry = described_class.create!(entry_type: :domain, value: 'fishy.example', status: :suspect, source: 'local')

      5.times { described_class.record_hit!(entry, ip: '198.51.100.10', visitor_token: 'same-visitor') }

      expect(entry.reload).to be_status_suspect
      expect(entry.hits).to eq(5)
    end

    it 'старые ключи вне окна 24ч не считаются' do
      entry = described_class.create!(entry_type: :domain, value: 'fishy.example', status: :suspect, source: 'local')
      stale = [{ 'ip' => '198.51.100.1', 'at' => 2.days.ago.iso8601 },
               { 'ip' => '198.51.100.2', 'at' => 2.days.ago.iso8601 }]
      entry.update_columns(hit_tokens: stale)

      described_class.record_hit!(entry, ip: '198.51.100.3', visitor_token: 'new-1')
      expect(entry.reload).to be_status_suspect
    end

    it 'blocked-запись не меняет статус от hits' do
      entry = described_class.create!(entry_type: :domain, value: 'known-spam.example', status: :blocked, source: 'local')

      4.times { |i| described_class.record_hit!(entry, ip: "198.51.100.#{i}", visitor_token: "v-#{i}") }

      expect(entry.reload).to be_status_blocked
    end

    it 'кворум не автоблокирует служебные записи фидов (шортенеры — только эвристика)' do
      entry = described_class.create!(entry_type: :domain, value: 'bit.ly',
                                      status: :suspect, source: 'hagezi_shorteners')

      %w[198.51.100.10 198.51.100.11 198.51.100.12].each do |ip|
        described_class.record_hit!(entry, ip: ip, visitor_token: 'v-x')
      end

      expect(entry.reload).to be_status_suspect
    end
  end

  describe '.ip_blocked?' do
    it 'точное совпадение по IP' do
      described_class.create!(entry_type: :ip, value: '203.0.113.66', status: :blocked, source: 'ipsum_l3')

      expect(described_class.ip_blocked?('203.0.113.66')).to be(true)
      expect(described_class.ip_blocked?('203.0.113.67')).to be(false)
      expect(described_class.ip_blocked?(nil)).to be(false)
    end

    it 'CIDR-подсеть из firehol-фида ловит хост внутри (botscout отдаёт и /31)' do
      Rails.cache.delete(described_class::CIDR_CACHE_KEY)
      described_class.create!(entry_type: :ip, value: '198.51.100.0/28', status: :blocked, source: 'firehol_botscout')

      expect(described_class.ip_blocked?('198.51.100.7')).to be(true)
      expect(described_class.ip_blocked?('198.51.100.20')).to be(false)
    end

    it 'мусорный IP не падает' do
      expect(described_class.ip_blocked?('not-an-ip')).to be(false)
    end
  end

  describe '.block_locally!' do
    it 'голый домен → domain-запись, blocked, source local' do
      result = described_class.block_locally!('WWW.Evil-Example.com')

      expect(result[:ok]).to be(true)
      entry = result[:value]
      expect(entry).to be_entry_type_domain
      expect(entry).to be_status_blocked
      expect(entry.source).to eq('local')
      expect(entry.value).to eq('evil-example.com')
      expect(entry.blocked_at).to be_present
    end

    it 'URL с путём → url-запись host+path (блок одной страницы, не хоста)' do
      result = described_class.block_locally!('https://t.me/spam_channel?utm_source=x')

      expect(result[:ok]).to be(true)
      entry = result[:value]
      expect(entry).to be_entry_type_url
      expect(entry.value).to eq('t.me/spam_channel')
    end

    it 'IDN-омограф пишется punycode-ключом: тот же ключ, что у фильтра' do
      result = described_class.block_locally!('http://sberbаnk.ru/login') # «а» кириллическая

      expect(result[:ok]).to be(true)
      expect(result[:value].value).to start_with('xn--')
    end

    it 'идемпотентен: повторный вызов не плодит записи' do
      described_class.block_locally!('botmasterru.com')

      expect { described_class.block_locally!('botmasterru.com') }
        .not_to change(described_class, :count)
    end

    it 'фидовая suspect-запись становится local blocked и больше не владение синка' do
      entry = described_class.create!(entry_type: :domain, value: 'fishy.example',
                                      status: :suspect, source: 'hagezi_tif')

      result = described_class.block_locally!('fishy.example')

      expect(result[:value].id).to eq(entry.id)
      expect(entry.reload).to be_status_blocked
      expect(entry.source).to eq('local')
    end

    it 'soft-deleted запись реанимируется той же строкой, без дублей' do
      entry = described_class.create!(entry_type: :domain, value: 'back.example',
                                      status: :blocked, source: 'phishing_domains')
      entry.update_columns(deleted_at: Time.current)

      result = described_class.block_locally!('back.example')

      expect(result[:ok]).to be(true)
      expect(result[:value].id).to eq(entry.id)
      expect(result[:value]).to be_status_blocked
      expect(described_class.unscoped.where(value_digest: described_class.digest_for('back.example')).count)
        .to eq(1)
      expect(described_class.find_by(value: 'back.example')).to eq(result[:value])
    end

    it 'ручной suspect: новый домен в карантин с source local' do
      result = described_class.block_locally!('watch.example', status: :suspect)

      expect(result[:ok]).to be(true)
      expect(result[:value]).to be_status_suspect
      expect(result[:value].blocked_at).to be_nil
    end

    it 'мусорный вход → ok false, запись не создаётся' do
      result = described_class.block_locally!('not a url')

      expect(result[:ok]).to be(false)
      expect(result[:error]).to eq(:invalid_url)
    end

    it 'невалидный статус → ok false' do
      result = described_class.block_locally!('evil.example', status: :nope)

      expect(result[:ok]).to be(false)
      expect(result[:error]).to eq(:invalid_status)
    end

    it 'IP-литерал → entry_type ip (не domain), иначе ip_blocked? его не матчит (issue #286)' do
      result = described_class.block_locally!('158.173.79.38')

      expect(result[:ok]).to be(true)
      entry = result[:value]
      expect(entry).to be_entry_type_ip
      expect(entry).to be_status_blocked
      expect(entry.source).to eq('local')
      expect(entry.value).to eq('158.173.79.38')
      expect(described_class.ip_blocked?('158.173.79.38')).to be(true)
    end

    it 'CIDR → ip-запись с подсетью, ловит хосты внутри через ip_blocked?' do
      Rails.cache.delete(described_class::CIDR_CACHE_KEY)
      result = described_class.block_locally!('45.128.232.0/24')

      expect(result[:value]).to be_entry_type_ip
      expect(result[:value].value).to eq('45.128.232.0/24')
      expect(described_class.ip_blocked?('45.128.232.202')).to be(true)
      expect(described_class.ip_blocked?('45.128.233.1')).to be(false)
    end

    it 'фидовая ip-запись перезаписывается local blocked (собственный кворум точнее фида)' do
      entry = described_class.create!(entry_type: :ip, value: '203.0.113.55',
                                      status: :blocked, source: 'ipsum_l3')

      result = described_class.block_locally!('203.0.113.55')

      expect(result[:value].id).to eq(entry.id)
      expect(entry.reload.source).to eq('local')
      expect(described_class.unscoped.where(value_digest: described_class.digest_for('203.0.113.55')).count)
        .to eq(1)
    end
  end

  describe '.record_gate_hit! (автоблок IP по дропам гейта, issue #286)' do
    let(:ip) { '198.51.100.77' }

    it 'первый hit создаёт локальную suspect-запись IP' do
      entry = described_class.record_gate_hit!(ip: ip)

      expect(entry).to be_entry_type_ip
      expect(entry).to be_status_suspect
      expect(entry.source).to eq('local')
      expect(entry.hits).to eq(1)
      expect(described_class.ip_blocked?(ip)).to be(false)
    end

    it 'IP_GATE_QUORUM дропов за окно → block_locally! (status blocked, source local)' do
      (described_class::IP_GATE_QUORUM - 1).times { described_class.record_gate_hit!(ip: ip) }
      expect(described_class.find_by(entry_type: :ip, value: ip)).to be_status_suspect

      entry = described_class.record_gate_hit!(ip: ip)

      expect(entry).to be_status_blocked
      expect(entry.source).to eq('local')
      expect(entry.blocked_at).to be_present
      expect(described_class.ip_blocked?(ip)).to be(true)
    end

    it 'дропы с одним visitor_token считаются каждый раз (флуд с одной вкладки)' do
      described_class::IP_GATE_QUORUM.times do
        described_class.record_gate_hit!(ip: ip, visitor_token: 'same-visitor')
      end

      expect(described_class.find_by(entry_type: :ip, value: ip)).to be_status_blocked
    end

    it 'дропы старше IP_GATE_WINDOW в кворум не считаются' do
      (described_class::IP_GATE_QUORUM - 1).times { described_class.record_gate_hit!(ip: ip) }
      travel described_class::IP_GATE_WINDOW + 1.minute

      (described_class::IP_GATE_QUORUM - 1).times { described_class.record_gate_hit!(ip: ip) }
      expect(described_class.find_by(entry_type: :ip, value: ip)).to be_status_suspect

      described_class.record_gate_hit!(ip: ip)
      expect(described_class.find_by(entry_type: :ip, value: ip)).to be_status_blocked
    end

    it 'уже заблокированный адрес не перезаписывает blocked_at' do
      described_class::IP_GATE_QUORUM.times { described_class.record_gate_hit!(ip: ip) }
      blocked_at = described_class.find_by(entry_type: :ip, value: ip).blocked_at

      travel 5.minutes
      described_class.record_gate_hit!(ip: ip)

      expect(described_class.find_by(entry_type: :ip, value: ip).blocked_at).to eq(blocked_at)
    end

    it 'soft-deleted запись реанимируется той же строкой' do
      entry = described_class.create!(entry_type: :ip, value: ip, status: :suspect, source: 'local')
      entry.update_columns(deleted_at: Time.current)

      result = described_class.record_gate_hit!(ip: ip)

      expect(result.id).to eq(entry.id)
      expect(result.deleted_at).to be_nil
      expect(result.hits).to eq(1)
    end

    it 'пустой и мусорный IP — no-op, записей нет' do
      expect(described_class.record_gate_hit!(ip: '')).to be_nil
      expect(described_class.record_gate_hit!(ip: 'not-an-ip')).to be_nil
      expect(described_class.entry_type_ip.count).to eq(0)
    end
  end

  describe '.record_hit! с dedup: false (флуд-счётчик гейта)' do
    it 'каждое событие пишет токен, даже с той же парой ip+visitor_token' do
      entry = described_class.create!(entry_type: :ip, value: '198.51.100.10', status: :suspect, source: 'local')

      3.times { described_class.record_hit!(entry, ip: '198.51.100.10', visitor_token: 'same', dedup: false) }

      expect(entry.reload.hits).to eq(3)
      expect(entry.hit_tokens.size).to eq(3)
    end

    it 'по умолчанию dedup включён — повторная пара токен не дублирует' do
      entry = described_class.create!(entry_type: :domain, value: 'fishy.example', status: :suspect, source: 'local')

      3.times { described_class.record_hit!(entry, ip: '198.51.100.10', visitor_token: 'same') }

      expect(entry.reload.hits).to eq(3)
      expect(entry.hit_tokens.size).to eq(1)
    end
  end

  # issue #288 — контактные идентификаторы лида (email/phone/visitor_token)
  # в блэклисте: бан пометкой спамом и сверка сабмита гейтом.
  describe '.block_contact_locally! / .contact_blocked?' do
    it 'пишет каждый известный идентификатор отдельной локальной blocked-записью' do
      entries = described_class.block_contact_locally!(
        email: 'Spam@Example.com', phone: '+7 (900) 123-45-67',
        visitor_token: 'vt-123', ip: '203.0.113.50'
      )

      expect(entries.map(&:entry_type)).to contain_exactly('email', 'phone', 'visitor_token', 'ip')
      expect(entries).to all(be_status_blocked)
      expect(entries.map(&:source)).to all(eq('local'))
    end

    it 'нормализует email и телефон к каноническому ключу' do
      described_class.block_contact_locally!(email: 'Spam@Example.com', phone: '8 (900) 123-45-67')

      expect(described_class.contact_blocked?(email: 'spam@example.com')).to be true
      expect(described_class.contact_blocked?(email: ' SPAM@example.COM ')).to be true
      expect(described_class.contact_blocked?(phone: '+79001234567')).to be true
      expect(described_class.contact_blocked?(phone: '89001234567')).to be true
    end

    it 'забаненный visitor_token матчится, чужой — нет' do
      described_class.block_contact_locally!(visitor_token: 'vt-spammer')

      expect(described_class.contact_blocked?(visitor_token: 'vt-spammer')).to be true
      expect(described_class.contact_blocked?(visitor_token: 'vt-human')).to be false
    end

    it 'IP уходит в entry_type ip и матчится через ip_blocked?' do
      described_class.block_contact_locally!(ip: '203.0.113.50')

      expect(described_class.ip_blocked?('203.0.113.50')).to be true
    end

    # issue #292 (решение #291-Б): пометка спамом шлёт IP в suspect-карантин —
    # адрес — не человек (CGNAT/прокси), мгновенный бан резал бы соседей.
    it 'IP с ip_status: :suspect — карантин без блока, контактные идентификаторы blocked' do
      entries = described_class.block_contact_locally!(
        email: 'spam@example.com', phone: '79001234567',
        visitor_token: 'vt-1', ip: '203.0.113.50', ip_status: :suspect
      )

      ip_entry = entries.find(&:entry_type_ip?)
      expect(ip_entry).to be_status_suspect
      expect(ip_entry.source).to eq('local')
      expect(described_class.ip_blocked?('203.0.113.50')).to be false
      expect(entries.reject(&:entry_type_ip?)).to all(be_status_blocked)
    end

    it 'suspect-IP добирается до blocked общим кворумом гейта (#286)' do
      described_class.block_contact_locally!(ip: '203.0.113.50', ip_status: :suspect)

      (described_class::IP_GATE_QUORUM - 1).times { described_class.record_gate_hit!(ip: '203.0.113.50') }
      expect(described_class.ip_blocked?('203.0.113.50')).to be false

      described_class.record_gate_hit!(ip: '203.0.113.50')
      entry = described_class.find_by(entry_type: :ip, value: '203.0.113.50')
      expect(entry).to be_status_blocked
      expect(described_class.ip_blocked?('203.0.113.50')).to be true
    end

    it 'suspect-пометка не понижает активный автоблок гейта' do
      described_class::IP_GATE_QUORUM.times { described_class.record_gate_hit!(ip: '203.0.113.50') }
      blocked_at = described_class.find_by(entry_type: :ip, value: '203.0.113.50').blocked_at

      entry = described_class.block_contact_locally!(ip: '203.0.113.50', ip_status: :suspect).first

      expect(entry).to be_status_blocked
      expect(entry.blocked_at).to eq(blocked_at)
      expect(described_class.ip_blocked?('203.0.113.50')).to be true
    end

    it 'пустой вход — пустой результат без записей' do
      expect(described_class.block_contact_locally!).to eq([])
      expect(described_class.count).to eq(0)
    end

    it 'мусорный телефон (<10 цифр) ключом не становится' do
      described_class.block_contact_locally!(phone: '123')

      expect(described_class.entry_type_phone.count).to eq(0)
      expect(described_class.contact_blocked?(phone: '123')).to be false
    end

    it 'suspect-запись контакта не блокирует' do
      described_class.block_contact_locally!(email: 'suspect@example.com')
      described_class.where(entry_type: :email).update_all(status: 'suspect')

      expect(described_class.contact_blocked?(email: 'suspect@example.com')).to be false
    end

    it 'soft-deleted запись контакта не блокирует (снятие бана из блэклиста)' do
      entry = described_class.block_contact_locally!(email: 'free@example.com').first
      entry.update_columns(deleted_at: Time.current)

      expect(described_class.contact_blocked?(email: 'free@example.com')).to be false
    end

    it 'повторный бан того же контакта идемпотентен (upsert той же строки)' do
      first = described_class.block_contact_locally!(email: 'dup@example.com').first
      second = described_class.block_contact_locally!(email: 'dup@example.com').first

      expect(second.id).to eq(first.id)
      expect(described_class.entry_type_email.count).to eq(1)
    end
  end
end
