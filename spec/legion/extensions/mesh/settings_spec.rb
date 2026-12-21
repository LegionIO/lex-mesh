# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'legion/extensions/mesh/settings'
require 'legion/extensions/mesh/actors/heartbeat'
require 'legion/extensions/mesh/actors/gossip'
require 'legion/extensions/mesh/actors/pending_expiry'
require 'legion/extensions/mesh/actors/silence_watchdog'

RSpec.describe Legion::Extensions::Mesh do
  let(:profile) { Legion::Extensions::Mesh::Helpers::PreferenceProfile }

  def observe(owner:, event:, agent: 'agent-a', **)
    profile.update_from_observation(owner_id: owner, agent_id: agent, signals: { observed_exchange_id: event })[:updated]
  end

  def cache_reply(peer:, **)
    profile.store_mesh_profile(agent_id: peer, source_agent_id: peer, profile: { verbosity: :concise })
  end

  before do
    profile.clear_mesh_cache!
    profile.clear_observations!
  end

  after do
    profile.clear_mesh_cache!
    profile.clear_observations!
  end

  it 'loads standalone profile and client defaults before host discovery and replays them on reload' do
    env = { 'LEGION_MODE' => 'lite', 'LEGION_DNS_BOOTSTRAP' => 'false' }
    messages, status = Open3.capture2e(env, RbConfig.ruby, '-Ilib', 'spec/fixtures/standalone_settings.rb')
    expect(status.success?).to be(true), messages
  end

  it 'isolates simultaneous overrides and keeps settings outside the Mesh namespace untouched' do
    values = %i[formal casual].map do |tone|
      Thread.new do
        config = { extensions: { mesh: { preferences: { defaults: { tone: tone } } }, other: { preferences: { defaults: { tone: :concise } } } } }
        Legion::Settings.with_overlay(config) { profile.default_profile[:tone] }
      end
    end
    expect(values.map(&:value)).to eq(%i[formal casual])
    expect(profile.default_profile[:tone]).to eq(:professional)
  end

  it 'honors live delegation limits through both task and delegation runners' do
    client = Legion::Extensions::Mesh::Client.new
    client.register(agent_id: 'target')
    expect(client.delegate(from: 'sender', to: 'target', task_context: 'one')).to include(success: true)
    Legion::Settings.with_overlay({ extensions: { mesh: { delegation: { max_active_per_agent: 1 } } } }) do
      expect(client.delegate(from: 'sender', to: 'target', task_context: 'two')).to include(error: :max_active_exceeded)
      expect(client.request_task(from: 'sender', to: 'target', task: 'work', payload: {})).to include(reason: :max_active_exceeded)
    end
    Legion::Settings.with_overlay({ extensions: { mesh: { delegation: { max_depth: 0 } } } }) do
      expect(client.delegate(from: 'sender', to: 'target', task_context: 'two')).to include(error: :max_depth_exceeded)
    end
    expect(client.delegate(from: 'sender', to: 'target', task_context: 'two')).to include(success: true)
  end

  it 'keeps the deployment defaults independent across registrations' do
    defaults = Legion::Extensions::Mesh.default_settings
    expect(defaults[:preferences]).to include(max_tracked_owners: 512, max_recent_events: 64, cache_ttl: 3600,
                                              lookup_ttl: 3600, query_ttl: 5, max_query_domains: 16, trust_threshold: 0.3)
    expect(defaults[:gaia_router][:max_pending]).to eq(128)
    expect(defaults[:routing]).to eq(max_hops: 3, message_history_limit: 1000)
    expect(defaults[:task_request][:timeout]).to eq(30)
    expect(defaults[:silence_timeout]).to eq(30)
    expect(defaults[:gossip][:peer_ttl]).to eq(60)
    expect(defaults[:peer_rate_window]).to eq(60)
    defaults[:preferences][:source_confidence][:llm_inference] = 0.99
    expect(Legion::Extensions::Mesh.default_settings[:preferences][:source_confidence][:llm_inference]).to eq(0.65)
  end

  it 'merges partial operator settings and accepts only typed public defaults' do
    config = { defaults: { format: 'markdown' }, source_confidence: { personality: 0.25 } }
    Legion::Settings.with_overlay({ extensions: { mesh: { preferences: config } } }) do
      expect(profile.default_profile).to include(format: :markdown, tone: :professional, sources: [:defaults])
      expect(profile.preference_instructions(profile: profile.default_profile)).to be_nil
      expect(profile.normalize_preference(domain: 'tone', value: :formal, source: 'personality')[:confidence]).to eq(0.25)
      expect(profile.normalize_preference(domain: 'tone', value: :formal)[:confidence]).to eq(1.0)
      expect(profile.public_fields(profile: profile.default_profile)).to eq(
        verbosity: :normal, tone: :professional, format: :markdown, technical_depth: :moderate
      )
    end
    expect(config[:defaults]).to eq(format: 'markdown')
    expect(profile.default_profile[:format]).to eq(:structured)
  end

  it 'rejects malformed, unsafe or non-finite policy instead of silently broadening a limit' do
    invalid = [false, { max_recent_events: 0 }, { max_recent_events: 65 }, { max_tracked_owners: 513 },
               { max_query_domains: 17 }, { lookup_ttl: 1.5 }, { cache_ttl: 0 }, { query_ttl: '5' },
               { trust_threshold: Float::NAN }, { trust_threshold: 1.1 }, { source_confidence: [] },
               { source_confidence: { untrusted: 0.2 } }, { source_confidence: { observation: 1.0 } },
               { source_confidence: { personality: Float::INFINITY } }, { source_confidence: { explicit: 0.6 } },
               { defaults: { custom: 'private data' } }, { defaults: { format: 'arbitrary instruction' } }]
    invalid.each do |options|
      Legion::Settings.with_overlay({ extensions: { mesh: { preferences: options } } }) { expect { profile.default_profile }.to raise_error(ArgumentError) }
    end
    Legion::Settings.with_overlay({ extensions: { mesh: { intervals: { heartbeat: 0 } } } }) { expect { Legion::Extensions::Mesh::Actor::Heartbeat.allocate.time }.to raise_error(ArgumentError) }
  end

  it 'reads the four timer intervals through Mesh settings' do
    Legion::Settings.with_overlay({ extensions: { mesh: { intervals: { heartbeat: 7, gossip: 11, pending_expiry: 25, silence_watchdog: 13 } } } }) do
      expect(Legion::Extensions::Mesh::Actor::Heartbeat.allocate.time).to eq(7)
      expect(Legion::Extensions::Mesh::Actor::Gossip.allocate.time).to eq(11)
      expect(Legion::Extensions::Mesh::Actor::PendingExpiry.allocate.time).to eq(25)
      expect(Legion::Extensions::Mesh::Actor::SilenceWatchdog.allocate.time).to eq(13)
    end
  end

  it 'applies source weights to turn projection without overriding a human choice' do
    seeds = [{ domain: 'tone', source: 'observation', value: 'casual' },
             { domain: 'tone', source: 'preference_learning', value: 'professional' }]
    expect(profile.for_turn(seeds: seeds).dig(:preferences, 'tone', :value)).to eq('professional')
    Legion::Settings.with_overlay({ extensions: { mesh: { preferences: { source_confidence: { observation: 0.95 } } } } }) do
      expect(profile.for_turn(seeds: seeds).dig(:preferences, 'tone', :value)).to eq('casual')
      entries = [{ domain: 'tone', value: 'formal', source: 'explicit' }]
      expect(profile.for_turn(seeds: seeds, entries: entries).dig(:preferences, 'tone', :value)).to eq('formal')
    end
  end

  it 'honors the bounded query domain count without admitting private or invalid fields' do
    Legion::Settings.with_overlay({ extensions: { mesh: { preferences: { max_query_domains: 3 } } } }) do
      expect(profile.peer_domains(domains: %i[verbosity private tone format])).to eq(%i[verbosity tone])
    end
  end

  it 'keeps the original deadline for pending requests and consumes each authorized response once' do
    tracker = Legion::Extensions::Mesh::Helpers::PendingRequests.new
    start = Time.now
    allow(Time).to receive(:now).and_return(start)
    Legion::Settings.with_overlay({ extensions: { mesh: { preferences: { query_ttl: 2 } } } }) { tracker.register(correlation_id: 'old', responder_id: 'a', callback: nil) }
    Legion::Settings.with_overlay({ extensions: { mesh: { preferences: { query_ttl: 20 } } } }) do
      tracker.register(correlation_id: 'new', responder_id: 'a', callback: nil)
      allow(Time).to receive(:now).and_return(start + 2)
      expect(tracker.resolve(correlation_id: 'old', responder_id: 'a', result: {})).to be(false)
      expect(tracker.resolve(correlation_id: 'new', responder_id: 'b', result: {})).to be(false)
      expect(tracker.resolve(correlation_id: 'new', responder_id: 'a', result: {})).to be(true)
      expect(tracker.resolve(correlation_id: 'new', responder_id: 'a', result: {})).to be(false)
    end
  end

  it 'bounds cache lookups by both the initial lifetime and the current lookup policy' do
    start = Time.now
    allow(Time).to receive(:now).and_return(start)
    allow(profile).to receive(:local_cache_connected?).and_return(false)
    Legion::Settings.with_overlay({ extensions: { mesh: { preferences: { cache_ttl: 2, lookup_ttl: 15 } } } }) { cache_reply(peer: 'cache') }
    Legion::Settings.with_overlay({ extensions: { mesh: { preferences: { cache_ttl: 20, lookup_ttl: 3 } } } }) { cache_reply(peer: 'lookup') }
    cache_reply(peer: 'changed')
    allow(Time).to receive(:now).and_return(start + 3)
    expect(profile.cached_mesh_profile(agent_id: 'cache', ttl: 30)).to be_nil
    expect(profile.cached_mesh_profile(agent_id: 'lookup')).to be_nil
    Legion::Settings.with_overlay({ extensions: { mesh: { preferences: { lookup_ttl: 2 } } } }) { expect(profile.cached_mesh_profile(agent_id: 'changed')).to be_nil }
    expect(profile.cached_mesh_profile(agent_id: 'changed')).to be_nil
  end

  it 'trims a reduced peer index in one read, also deleting retired local cache slots' do
    storage = {}
    allow(profile).to receive(:local_cache_connected?).and_return(true)
    allow(profile).to receive(:local_cache_set) do |key, fields, ttl:|
      expect(ttl).to eq(40)
      storage[key] = fields
    end
    allow(profile).to receive(:local_cache_delete) { |key| storage.delete(key) }
    allow(profile).to receive(:local_cache_get) { |key| storage.fetch(key) }
    Legion::Settings.with_overlay({ extensions: { mesh: { preferences: { cache_ttl: 40 } } } }) { %w[first second last].each { |peer| cache_reply(peer: peer) } }
    Legion::Settings.with_overlay({ extensions: { mesh: { preferences: { max_tracked_owners: 1 } } } }) do
      expect(profile.cached_mesh_profile(agent_id: 'first')).to be_nil
      expect(profile.cached_mesh_profile(agent_id: 'last')).to eq(verbosity: :concise)
      expect(storage.size).to eq(1)
    end
    expect(profile.cached_mesh_profile(agent_id: 'second')).to be_nil
  end

  it 'prevents a reduced count limit or shorter window from reviving an active replay' do
    Legion::Settings.with_overlay({ extensions: { mesh: { preferences: { max_recent_events: 3 } } } }) { expect(observe(owner: 'owner', event: 'first')).to be(true) }
    Legion::Settings.with_overlay({ extensions: { mesh: { preferences: { max_recent_events: 1, max_tracked_owners: 1 } } } }) do
      expect(observe(owner: 'owner', event: 'second')).to be(true)
      expect(observe(owner: 'other', event: 'first')).to be(true)
      expect(profile.observation_counts(agent_id: 'agent-a')).to eq('other' => 1)
      expect(observe(owner: 'owner', event: 'first')).to be(false)
      expect(observe(owner: 'owner', agent: 'agent-b', event: 'first')).to be(true)
      expect(observe(owner: 'owner', event: 'third')).to be(true)
      expect(observe(owner: 'owner', event: 'second')).to be(true)
      expect(observe(owner: 'owner', event: 'first')).to be(true)
    end
  end
end
