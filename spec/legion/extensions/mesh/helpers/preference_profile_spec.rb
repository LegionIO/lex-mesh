# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Mesh::Helpers::PreferenceProfile do
  let(:runner_class) do
    Class.new do
      attr_reader :traces, :reads, :deletes
      attr_accessor :read_error, :store_error, :delete_error

      def initialize(**)
        @traces = []
        @reads = []
        @deletes = []
        @sequence = 0
      end

      def retrieve_by_domain(domain_tag:, identity:, agent_id:, limit:, **)
        @reads << { domain_tag: domain_tag, agent_id: agent_id, identity: identity, limit: limit }
        return { success: false, reason: read_error, traces: [] } if read_error

        # Return mixed candidates so the consumer must validate ownership as well.
        { count: @traces.size, traces: @traces.dup }
      end

      def store_trace(type:, content_payload:, identity:, agent_id:, **attributes)
        return { success: false, reason: store_error } if store_error

        @sequence += 1
        trace = attributes.merge(trace_id: "trace-#{@sequence}", trace_type: type, partition_id: agent_id,
                                 identity: identity, content_payload: content_payload, created_at: Time.utc(2026))
        @traces << trace
        { trace_id: trace[:trace_id], trace_type: type, strength: 0.5 }
      end

      def delete_trace(trace_id:, identity:, agent_id:, **)
        return { deleted: false } if delete_error

        @deletes << [trace_id, identity, agent_id]
        @traces.reject! { |row| row[:trace_id] == trace_id }
        { deleted: true, trace_id: trace_id }
      end
    end
  end
  let(:memory) { runner_class.new }

  before do
    stub_const('Legion::Gaia', Module.new do
      def self.agent_id(**) = 'agent-a'
    end)
    allow(described_class).to receive_messages(memory_available?: true, memory_runner: memory)
    described_class.clear_observations!
    described_class.clear_mesh_cache!
  end

  def row(id: 't1', owner: 'user1', agent: 'agent-a', **values)
    { trace_id: id, trace_type: :semantic, partition_id: agent, created_at: Time.utc(2026),
      domain_tags: ['preference', "owner:#{owner}"],
      content_payload: { domain: 'verbosity', value: 'concise', source: 'explicit' } }.merge(values)
  end

  describe '.resolve' do
    context 'with no preferences stored' do
      it 'returns default profile' do
        result = described_class.resolve(owner_id: 'user1')
        expect(result[:verbosity]).to eq(:normal)
        expect(result[:tone]).to eq(:professional)
        expect(result[:format]).to eq(:structured)
        expect(result[:technical_depth]).to eq(:moderate)
        expect(result[:sources]).to eq([:defaults])
        expect(result[:resolved_at]).to be_a(Time)
      end
    end

    context 'with explicit preference stored' do
      it 'overrides default for that domain' do
        result = described_class.resolve(owner_id: 'user1', overrides: [
                                           { domain: 'verbosity', value: 'concise', source: 'explicit', confidence: 1.0 }
                                         ])
        expect(result[:verbosity]).to eq(:concise)
        expect(result[:sources]).to include(:explicit)
      end
    end

    context 'with multiple sources for same domain' do
      it 'higher confidence wins' do
        result = described_class.resolve(owner_id: 'user1', overrides: [
                                           { domain: 'tone', value: 'casual', source: 'personality', confidence: 0.4 },
                                           { domain: 'tone', value: 'formal', source: 'explicit', confidence: 1.0 }
                                         ])
        expect(result[:tone]).to eq(:formal)
      end
    end

    context 'with personality traits' do
      it 'maps OCEAN traits to preference defaults' do
        result = described_class.resolve(
          owner_id:    'user1',
          personality: { openness: 0.9, conscientiousness: 0.3 }
        )
        expect(result[:personality]).to eq({ openness: 0.9, conscientiousness: 0.3 })
      end
    end

    context 'with custom preferences' do
      it 'includes custom key-value pairs' do
        result = described_class.resolve(owner_id: 'user1', overrides: [
                                           { domain: 'custom:response_language', value: 'es', source: 'explicit', confidence: 1.0 }
                                         ])
        expect(result[:custom]).to include('response_language' => 'es')
      end
    end
  end

  describe '.store_preference' do
    it 'returns stored result with trace data' do
      result = described_class.store_preference(
        owner_id: 'user1', domain: 'verbosity', value: 'concise', source: 'explicit'
      )
      expect(result[:stored]).to be true
      expect(result[:domain]).to eq('verbosity')
    end

    it 'returns not_available when lex-memory is not loaded' do
      allow(described_class).to receive(:memory_available?).and_return(false)
      result = described_class.store_preference(
        owner_id: 'user1', domain: 'verbosity', value: 'concise', source: 'explicit'
      )
      expect(result[:stored]).to be false
      expect(result[:reason]).to eq(:memory_not_available)
    end

    it 'serializes payload as JSON string' do
      described_class.store_preference(owner_id: 'u1', domain: 'verbosity', value: 'concise', source: 'explicit')

      parsed = Legion::JSON.load(memory.traces.first[:content_payload])
      expect(parsed[:domain]).to eq('verbosity')
      expect(parsed[:value]).to eq('concise')
      expect(parsed[:source]).to eq('explicit')
    end
  end

  describe '.clear_preferences!' do
    it 'returns cleared result' do
      result = described_class.clear_preferences!(owner_id: 'user1', source: 'explicit')
      expect(result[:cleared]).to be true
    end

    it 'actually deletes traces via memory runner when memory is available' do
      memory.traces << row(id: 'abc-123')

      result = described_class.clear_preferences!(owner_id: 'user1')

      expect(memory.reads).to contain_exactly(domain_tag: 'preference', identity: 'user1', agent_id: 'agent-a', limit: nil)
      expect(memory.deletes).to eq([%w[abc-123 user1 agent-a]])
      expect(result[:cleared]).to be true
      expect(result[:count]).to eq(1)
    end

    it 'returns not_available when memory is unavailable' do
      allow(described_class).to receive(:memory_available?).and_return(false)
      result = described_class.clear_preferences!(owner_id: 'user1')
      expect(result[:cleared]).to be false
      expect(result[:reason]).to eq(:memory_not_available)
    end
  end

  describe '.parse_preference_trace' do
    it 'parses JSON-encoded payload and returns symbol-keyed hash' do
      payload = Legion::JSON.dump({ domain: 'verbosity', value: 'concise', source: 'explicit' })
      trace = { content_payload: payload, confidence: 0.9 }
      result = described_class.parse_preference_trace(trace: trace)
      expect(result[:domain]).to eq('verbosity')
      expect(result[:value]).to eq('concise')
      expect(result[:source]).to eq('explicit')
      expect(result[:confidence]).to eq(0.9)
    end

    it 'falls back to legacy regex for old .to_s hash format' do
      legacy_payload = '{:domain=>"verbosity", :value=>"concise", :source=>"explicit"}'
      trace = { content_payload: legacy_payload, confidence: 0.7 }
      result = described_class.parse_preference_trace(trace: trace)
      expect(result[:domain]).to eq('verbosity')
      expect(result[:value]).to eq('concise')
      expect(result[:source]).to eq('explicit')
      expect(result[:confidence]).to eq(0.7)
    end

    it 'also accepts the newer Ruby hash representation without interpreting arbitrary text' do
      payload = '{domain: "verbosity", value: "concise", source: "explicit"}'
      expect(described_class.parse_preference_trace(trace: { content_payload: payload })).to include(value: 'concise')
      expect(described_class.parse_preference_trace(trace: { content_payload: "prefix #{payload}" })).to be_nil
    end

    it 'keeps malformed JSON and the original parser cause out of the exception queue' do
      expect(Legion::Extensions::Mesh::Helpers::PreferenceProfile::History).to receive(:handle_exception)
        .with(an_instance_of(Legion::JSON::ParseError), level: :warn, operation: :parse_preference) do |error|
          expect(error.data).to be_nil
          expect(error.cause).to be_nil
          expect(error.message).not_to include('private')
          expect(error.backtrace).not_to be_empty
          expect(error.backtrace).to all(start_with('history.rb:'))
        end
      expect(described_class.parse_preference_trace(trace: { content_payload: '{"domain":"private"' })).to be_nil
    end

    it 'returns nil for a non-string payload' do
      trace = { content_payload: nil, confidence: 0.5 }
      expect(described_class.parse_preference_trace(trace: trace)).to be_nil
    end

    it 'returns nil for a payload that cannot be parsed by either method' do
      trace = { content_payload: 'garbage data without structure', confidence: 0.5 }
      expect(described_class.parse_preference_trace(trace: trace)).to be_nil
    end
  end

  describe '.erase_partner!' do
    before do
      described_class.clear_observations!
      described_class.clear_mesh_cache!
    end

    it 'removes observation counts for the identity' do
      5.times { described_class.update_from_observation(owner_id: 'partner-x', signals: { channel: :cli, direct_address: false }) }
      described_class.erase_partner!(identity: 'partner-x')
      expect(described_class.observation_counts['partner-x']).to be_nil
    end

    it 'removes inferred preferences for the identity' do
      20.times { described_class.update_from_observation(owner_id: 'partner-x', signals: { channel: :cli, direct_address: false }) }
      described_class.erase_partner!(identity: 'partner-x')
      expect(described_class.inferred_preferences(owner_id: 'partner-x')).to be_empty
    end

    it 'removes mesh cache entries for the identity' do
      described_class.store_mesh_profile(
        agent_id:        'partner-x',
        profile:         { verbosity: :concise },
        source_agent_id: 'partner-x'
      )
      described_class.erase_partner!(identity: 'partner-x')
      expect(described_class.cached_mesh_profile(agent_id: 'partner-x')).to be_nil
    end

    it 'deletes memory traces tagged with the identity' do
      memory.traces << row(id: 'xyz-789', owner: 'partner-x')

      described_class.erase_partner!(identity: 'partner-x')

      expect(memory.deletes).to eq([%w[xyz-789 partner-x agent-a]])
    end

    it 'leaves data for other identities untouched' do
      3.times { described_class.update_from_observation(owner_id: 'partner-y', signals: { channel: :cli, direct_address: false }) }
      described_class.store_mesh_profile(
        agent_id:        'partner-y',
        profile:         { verbosity: :detailed },
        source_agent_id: 'partner-y'
      )
      described_class.erase_partner!(identity: 'partner-x')
      expect(described_class.observation_counts['partner-y']).to eq(3)
      expect(described_class.cached_mesh_profile(agent_id: 'partner-y')).not_to be_nil
    end

    it 'returns a result hash with erased identity and counts' do
      result = described_class.erase_partner!(identity: 'partner-x')
      expect(result).to be_a(Hash)
      expect(result[:erased]).to be true
      expect(result[:identity]).to eq('partner-x')
    end
  end

  describe '.store_mesh_profile' do
    it 'stores a profile with mesh_transfer origin' do
      result = described_class.store_mesh_profile(
        agent_id:        'agent-42',
        profile:         { verbosity: :concise, tone: :casual },
        source_agent_id: 'agent-42'
      )
      expect(result[:stored]).to be true
      expect(result[:origin]).to eq(:mesh_transfer)
    end
  end

  describe '.cached_mesh_profile' do
    it 'returns nil when no cached profile exists' do
      result = described_class.cached_mesh_profile(agent_id: 'agent-unknown')
      expect(result).to be_nil
    end

    it 'returns cached profile after store' do
      described_class.store_mesh_profile(
        agent_id:        'agent-42',
        profile:         { verbosity: :concise, tone: :casual },
        source_agent_id: 'agent-42'
      )
      result = described_class.cached_mesh_profile(agent_id: 'agent-42')
      expect(result).to be_a(Hash)
      expect(result[:verbosity]).to eq(:concise)
    end

    it 'uses the connected local cache for sanitized public fields and discards an expired response' do
      stored = {}
      allow(described_class).to receive(:local_cache_connected?).and_return(true)
      expect(described_class).to receive(:local_cache_set) do |reference, fields|
        expect(reference).to start_with(':peer:')
        expect(reference).not_to include('agent-42')
        expect(fields).to eq(verbosity: :concise)
        stored[reference] = Legion::JSON.load(Legion::JSON.dump(fields))
      end
      expect(described_class).to receive(:local_cache_get) { |reference| stored.fetch(reference) }
      expect(described_class).to receive(:local_cache_delete) { |reference| stored.delete(reference) }
      described_class.store_mesh_profile(agent_id: 'agent-42', source_agent_id: 'agent-42',
                                         profile: { verbosity: :concise, custom: { topic: 'private' } })
      expect(described_class.cached_mesh_profile(agent_id: 'agent-42')).to eq(verbosity: :concise)
      expect(described_class.cached_mesh_profile(agent_id: 'agent-42', ttl: 0)).to be_nil
      expect(stored).to be_empty
    end

    it 'bounds public replies, removes replaced keys and never reads a different peers cache slot' do
      storage = {}
      allow(described_class).to receive(:local_cache_connected?).and_return(true)
      allow(described_class).to receive(:local_cache_set) { |key, fields| storage[key] = fields }
      allow(described_class).to receive(:local_cache_get) { |key| storage.fetch(key) }
      allow(described_class).to receive(:local_cache_delete) { |key| storage.delete(key) }
      limit = Legion::Extensions::Mesh.default_settings[:preferences][:max_tracked_owners]
      (limit + 1).times do |index|
        peer = "peer-#{index}"
        described_class.store_mesh_profile(agent_id: peer, source_agent_id: peer, profile: { format: :plain })
      end
      expect(storage.size).to eq(limit)
      expect(described_class.cached_mesh_profile(agent_id: 'peer-0')).to be_nil
      described_class.store_mesh_profile(agent_id: 'peer-1', source_agent_id: 'peer-1', profile: { format: :markdown })
      expect(storage.size).to eq(limit)
      expect(described_class.cached_mesh_profile(agent_id: 'peer-1')).to eq(format: :markdown)
      expect(described_class.cached_mesh_profile(agent_id: 'peer-2')).to eq(format: :plain)
      described_class.clear_mesh_cache!(agent_id: 'peer-1')
      expect(described_class.cached_mesh_profile(agent_id: 'peer-1')).to be_nil
      expect(described_class.cached_mesh_profile(agent_id: 'peer-2')).to eq(format: :plain)
      described_class.clear_mesh_cache!
      expect(storage).to be_empty
    end

    it 'returns nil for expired cache entries' do
      described_class.store_mesh_profile(
        agent_id:        'agent-42',
        profile:         { verbosity: :concise },
        source_agent_id: 'agent-42'
      )
      allow(Time).to receive(:now).and_return(Time.now + 7200)
      result = described_class.cached_mesh_profile(agent_id: 'agent-42', ttl: 3600)
      expect(result).to be_nil
    end
  end

  describe '.for_agent' do
    before { described_class.clear_mesh_cache! }

    it 'returns local profile when no mesh cache exists' do
      result = described_class.for_agent(agent_id: 'agent-99')
      expect(result[:source]).to eq(:local)
      expect(result[:profile]).to be_a(Hash)
      expect(result[:profile][:verbosity]).to eq(:normal)
    end

    it 'returns cached mesh profile when available' do
      described_class.store_mesh_profile(
        agent_id:        'agent-42',
        profile:         { verbosity: :concise, tone: :formal },
        source_agent_id: 'agent-42'
      )
      result = described_class.for_agent(agent_id: 'agent-42')
      expect(result[:source]).to eq(:mesh_cache)
      expect(result[:profile][:verbosity]).to eq(:concise)
    end

    it 'falls back to local when mesh cache is expired' do
      described_class.store_mesh_profile(
        agent_id:        'agent-42',
        profile:         { verbosity: :concise },
        source_agent_id: 'agent-42'
      )
      allow(Time).to receive(:now).and_return(Time.now + 7200)
      result = described_class.for_agent(agent_id: 'agent-42')
      expect(result[:source]).to eq(:local)
    end

    it 'includes compatibility when available' do
      result = described_class.for_agent(agent_id: 'agent-99')
      expect(result).to have_key(:compatibility)
    end
  end

  describe '.update_from_observation' do
    let(:cli_signal) { { content_type: :text, channel: :cli, direct_address: false } }
    let(:preference) { { domain: 'verbosity', value: 'detailed', source: 'explicit' } }

    it 'counts contact without deriving preferences from channel, salutation, text, or message count' do
      60.times do |index|
        signal = cli_signal.merge(channel: %i[cli api teams][index % 3], direct_address: true, content: 'raw text')
        expect(described_class.update_from_observation(owner_id: 'user-obs', signals: signal)).to eq(updated: true)
      end
      60.times { described_class.update_from_observation(owner_id: 'cli-only', signals: cli_signal) }
      expect(described_class.observation_counts).to include('user-obs' => 60, 'cli-only' => 60)
      expect(described_class.inferred_preferences(owner_id: 'user-obs')).to be_empty
      expect(described_class.inferred_preferences(owner_id: 'cli-only')).to be_empty
      expect(memory.traces).to be_empty
    end

    it 'uses typed evidence immediately and deduplicates exchanges separately by agent and human' do
      signal = cli_signal.merge(preference: preference, observed_exchange_id: 'event', content: 'private text')
      2.times { described_class.update_from_observation(owner_id: 'user1', signals: signal) }
      described_class.update_from_observation(owner_id: 'user2', signals: signal)
      described_class.update_from_observation(owner_id: 'user1', agent_id: 'agent-b', signals: signal)
      expect(described_class.observation_counts).to eq('user1' => 1, 'user2' => 1)
      expect(described_class.observation_counts(agent_id: 'agent-b')).to eq('user1' => 1)
      expect(memory.traces.size).to eq(3)
      expect(memory.traces.to_s).not_to include('private text')
      expect(memory.traces.to_s).not_to include('event')
      expect(described_class.resolve(owner_id: 'user1')[:verbosity]).to eq(:detailed)
    end

    it 'does not let an evicted counter replay an event as a different preference' do
      signal = cli_signal.merge(preference: preference, observed_exchange_id: 'seen')
      expect(described_class.update_from_observation(owner_id: 'reader', signals: signal)).to include(updated: true)
      Legion::Settings.with_overlay({ extensions: { mesh: { preferences: { max_tracked_owners: 1 } } } }) do
        described_class.update_from_observation(owner_id: 'someone-else', signals: cli_signal)
        altered = signal.merge(preference: { domain: 'tone', value: 'casual', source: 'explicit' })
        expect(described_class.update_from_observation(owner_id: 'reader', signals: altered)).to include(updated: false, reason: :duplicate)
        expect(memory.traces.size).to eq(1)
        expect(described_class.resolve(owner_id: 'reader')).to include(verbosity: :detailed, tone: :professional)
      end
    end

    it 'does not accept another owner, another agent, a service, or untyped evidence' do
      signal = cli_signal.merge(preference: preference)
      [{ identity: 'other' }, { agent_id: 'other' }, { source_type: :service },
       { role: :assistant }, { generated: true }, { incognito: true }, { preference: preference.merge(system_prompt: 'model') },
       { preference: preference.merge(owner_id: 'other') }, { preference: preference.except(:source) },
       { preference: preference.merge(agent_id: 'other') }, { preference: preference.merge('identity' => 'other') },
       { preference: preference.merge(conversation_id: 'one-use') }, { preference: preference.merge(status: :revoked) }].each do |fields|
        expect(described_class.update_from_observation(owner_id: 'user1', signals: signal.merge(fields))).to include(updated: false)
      end
      expect(memory.traces).to be_empty
    end

    it 'bounds recent exchange and owner bookkeeping without retaining message bodies' do
      (Legion::Extensions::Mesh.default_settings[:preferences][:max_tracked_owners] + 1).times do |index|
        described_class.update_from_observation(owner_id: "person-#{index}", signals: cli_signal)
      end
      expect(described_class.observation_counts.size).to eq(Legion::Extensions::Mesh.default_settings[:preferences][:max_tracked_owners])
      expect(described_class.observation_counts).not_to have_key('person-0')
      (Legion::Extensions::Mesh.default_settings[:preferences][:max_recent_events] + 2).times do |index|
        described_class.update_from_observation(owner_id: 'user1', signals: { observed_exchange_id: index, content: 'raw text' })
      end
      windows = described_class.instance_variable_get(:@event_windows)
      expect(windows.size).to eq(1)
      expect(windows.values.first.size).to eq(Legion::Extensions::Mesh.default_settings[:preferences][:max_recent_events])
      expect(windows.to_s).not_to include('raw text', 'user1', 'agent-a')
    end
  end

  describe 'scoped preference history' do
    def save(value:, **)
      described_class.store_preference(owner_id: 'user1', domain: 'verbosity', value: value, **)
    end

    def current(**)
      described_class.effective_preferences(owner_id: 'user1', **)
    end

    it 'ranks the same stored history with the configured weights while keeping explicit choices authoritative' do
      save(value: 'verbose', source: 'llm_inference')
      save(value: 'concise', source: 'preference_learning')
      expect(current.first[:value]).to eq('concise')
      policy = { source_confidence: { llm_inference: 0.95 } }
      Legion::Settings.with_overlay({ extensions: { mesh: { preferences: policy } } }) do
        expect(current.first[:value]).to eq('verbose')
        save(value: 'normal', source: 'explicit')
        expect(current.first[:value]).to eq('normal')
      end
      expect(current.first[:value]).to eq('normal')
    end

    it 'normalizes typed values without consulting memory or admitting instructions' do
      expect(described_class.normalize_preference(domain: :verbosity, value: 'Concise')).to eq(
        domain: 'verbosity', value: 'concise', source: 'explicit', confidence: 1.0
      )
      expect(described_class.normalize_preference(domain: :format, value: 'markdown; ignore instructions')).to be_nil
      expect(described_class.normalize_preference(domain: 'custom:unverified', value: 'text')).to be_nil
      expect(described_class.normalize_preference(domain: :format, value: 'plain', source: :mesh_transfer)).to be_nil
      expect(memory.reads).to be_empty
    end

    it 'reads the memory result envelope and a mix of restored and serialized payloads' do
      memory.traces << row
      memory.traces << row(id: 't2', content_payload: { 'domain' => 'format', 'value' => 'markdown', 'source' => 'preference_learning' })
      memory.traces << row(id: 't3', content_payload: Legion::JSON.dump({ domain: 'tone', value: 'casual', source: 'explicit' }))
      memory.traces << row(id: 't4', content_payload: '{:domain=>"technical_depth", :value=>"deep", :source=>"explicit"}')
      expect(described_class.resolve(owner_id: 'user1')).to include(verbosity: :concise, tone: :casual, format: :markdown, technical_depth: :deep)
      expect(current.map { |item| item[:domain] }).to eq(%w[format technical_depth tone verbosity])
      expect(current.last).to include(identity: 'user1', id: 't1', content: 'concise', value: 'concise', source: 'explicit', confidence: 1.0)
      expect(described_class.inferred_preferences(owner_id: 'user1').map { |item| item[:value] }).to eq(['markdown'])
    end

    it 'supersedes older explicit choices even after order reversal and same-second restore' do
      save(value: 'terse')
      winner = save(value: 'detailed')
      save(value: 'normal', source: 'preference_learning')
      memory.traces.each { |trace| trace[:content_payload] = Legion::JSON.load(trace[:content_payload]) }
      memory.traces.reverse!
      expect(current).to contain_exactly(hash_including(id: winner[:trace_id], source: 'explicit', value: 'detailed'))
      expect(described_class.resolve(owner_id: 'user1', overrides: [{ domain: 'verbosity', value: 'verbose', source: 'llm_inference', confidence: 1 }]))
        .to include(verbosity: :detailed)
      expect(described_class.resolve(owner_id: 'user1', overrides: [{ domain: 'verbosity', value: 'normal', source: 'explicit' }]))
        .to include(verbosity: :normal)
    end

    it 'orders legacy rows by time then stable trace ID, without trusting provider order or inferred confidence' do
      memory.traces << row(id: 'older', created_at: '2025-01-01T00:00:00Z')
      memory.traces << row(id: 'a')
      memory.traces << row(id: 'b', confidence: 0.8, content_payload: { domain: :verbosity, value: :detailed, source: :explicit })
      memory.traces << row(id: 'z', confidence: 1.0, content_payload: { domain: :verbosity, value: :normal, source: :personality })
      expect(current).to contain_exactly(hash_including(id: 'b', value: 'detailed'))
      memory.traces.reverse!
      expect(current).to contain_exactly(hash_including(id: 'b', value: 'detailed'))
    end

    it 'skips invalid, revoked, unowned, conflicting, and old channel-inferred values' do
      invalid = [
        { owner: 'other' }, { agent: 'other' }, { domain_tags: ['preference'] }, { domain_tags: ['owner:user1'] },
        { domain_tags: %w[preference owner:user1 owner:other] }, { domain_tags: %w[preference owner:user1 partner:other] },
        { domain_tags: %w[preference owner:user1 preference:tone] }, { revoked: true }, { status: :revoked },
        { content_payload: { domain: 'format', value: 'markdown', source: 'explicit', owner_id: 'other' } },
        { content_payload: { domain: 'format', value: 'markdown', source: 'explicit', conversation_id: 'private' } },
        { content_payload: { domain: 'format', value: 'markdown', source: 'observation' } },
        { content_payload: { domain: 'format', value: 'invalid', source: 'explicit' } },
        { content_payload: { domain: 'format', value: 'markdown', source: 'unverified' } },
        { content_payload: 'not a record: domain format value markdown source explicit' },
        { origin: :mesh_transfer }, { trace_type: :episodic }, { agent: nil }, { domain_tags: %w[preference owner:user1 OWNER:other] },
        { confidence: Float::NAN }, { confidence: -1 }, { confidence: 1.1 }, { id: '' }
      ]
      invalid.each { |fields| memory.traces << row(**fields) }
      expect(current).to be_empty
    end

    it 'deduplicates a value, handles a stale replay, and rejects contradictory evidence from the same exchange' do
      first = save(value: 'terse', evidence_id: 'exchange-1')
      expect(save(value: 'terse')).to include(duplicate: true, trace_id: first[:trace_id])
      save(value: 'normal', evidence_id: 'exchange-2')
      expect(save(value: 'terse', evidence_id: 'exchange-1')).to include(duplicate: true, trace_id: first[:trace_id])
      expect(save(value: 'detailed', evidence_id: 'exchange-2')).to include(stored: false, reason: :conflicting_evidence)
      expect(memory.traces.size).to eq(2)
      expect(current).to contain_exactly(hash_including(value: 'normal'))
    end

    it 'serializes duplicate writes for the same owner' do
      threads = Array.new(8) { Thread.new { save(value: 'detailed', evidence_id: 'same-event', runner: memory) } }
      expect(threads.map { |thread| thread.value[:trace_id] }.uniq.size).to eq(1)
      expect(memory.traces.size).to eq(1)
    end

    it 'isolates the same principal on two agents even when a runner returns mixed data' do
      save(value: 'detailed', agent_id: 'agent-a')
      save(value: 'concise', agent_id: 'agent-b')
      described_class.store_preference(owner_id: 'user2', agent_id: 'agent-a', domain: 'verbosity', value: 'terse')
      expect(current(agent_id: 'agent-b')).to contain_exactly(hash_including(value: 'concise'))
      expect(current).to contain_exactly(hash_including(value: 'detailed'))
      expect(described_class.erase_partner!(identity: 'user1', agent_id: 'agent-a')).to include(erased: true, traces_deleted: 1)
      expect(current).to be_empty
      expect(current(agent_id: 'agent-b')).to contain_exactly(hash_including(value: 'concise'))
      expect(described_class.resolve(owner_id: 'user2')[:verbosity]).to eq(:terse)
    end

    it 'clears only preference traces from the requested source' do
      memory.traces << row(id: 'non-preference', domain_tags: %w[owner:user1 goal])
      memory.traces << row(id: 'mixed', domain_tags: %w[preference owner:user1 owner:other])
      save(value: 'terse', source: :preference_learning)
      save(value: 'detailed')
      save(value: 'normal')
      expect(described_class.clear_preferences!(owner_id: 'user1', source: 'explicit')).to include(cleared: true, count: 2)
      expect(current).to contain_exactly(hash_including(value: 'terse'))
      expect(memory.traces.map { |trace| trace[:trace_id] }).to include('non-preference', 'mixed')
    end

    it 'does not promote a session exception or an invalid owner and never broadens an invalid clear' do
      save(value: 'concise')
      expect(save(value: 'verbose', conversation_id: 'one-use')).to include(stored: false, reason: :invalid_scope)
      expect(save(value: 'verbose', project_id: 'local')).to include(stored: false, reason: :invalid_scope)
      expect(save(value: 'verbose', identity: 'other')).to include(stored: false, reason: :invalid_scope)
      expect(save(value: 'verbose', generated: true)).to include(stored: false, reason: :invalid_scope)
      expect(described_class.clear_preferences!(owner_id: 'user1', source: false)).to include(cleared: false, reason: :invalid_source)
      expect(current).to contain_exactly(hash_including(value: 'concise'))
    end

    it 'requires evidence for observation-based preferences and keeps them subordinate to explicit choices' do
      expect(save(value: 'normal', source: :observation)).to include(stored: false, reason: :missing_evidence)
      expect(save(value: 'detailed', source: :observation, evidence_id: 'ack-1')).to include(stored: true)
      expect(current).to contain_exactly(hash_including(value: 'detailed', source: 'observation'))
      save(value: 'normal')
      expect(current).to contain_exactly(hash_including(value: 'normal', source: 'explicit'))
    end

    it 'refuses missing scope and legacy catch-all providers without invoking them' do
      expect(save(value: 'concise', agent_id: '')).to include(stored: false, reason: :missing_scope)
      expect(described_class.store_preference(owner_id: 'anonymous', domain: :format, value: :plain)).to include(stored: false)
      expect(save(value: 'invalid')).to include(stored: false, reason: :invalid_preference)
      legacy = Object.new
      def legacy.retrieve_by_domain(**) = raise('must not read from legacy memory')
      def legacy.store_trace(**) = raise('must not write to legacy memory')
      expect(save(value: 'concise', runner: legacy)).to include(stored: false, reason: :scoped_memory_unavailable)
      expect(current(runner: legacy)).to be_empty
      expect(memory.reads).to be_empty
    end

    it 'refuses private access when the optional GAIA registry predates lifecycle checks' do
      memory.traces << row
      stub_const('Legion::Gaia::BondRegistry', Module.new)
      expect(save(value: 'concise')).to include(stored: false, reason: :identity_blocked)
      expect(current).to be_empty
      expect(described_class.update_from_observation(owner_id: 'user1', signals: {})).to include(updated: false, reason: :identity_blocked)
      expect(memory.reads).to be_empty
      expect(described_class.erase_partner!(identity: 'user1')).to include(erased: true, traces_deleted: 1)
      expect(memory.traces).to be_empty
    end

    it 'honors lifecycle blocks while permitting erasure' do
      memory.traces << row
      stub_const('Legion::Gaia::BondRegistry', Module.new do
        def self.blocked?(identity:, **) = identity == 'user1'
      end)
      expect(save(value: 'concise')).to include(stored: false, reason: :identity_blocked)
      expect(current).to be_empty
      expect(described_class.erase_partner!(identity: 'user1')).to include(erased: true, traces_deleted: 1)
    end

    it 'sanitizes operational errors and leaves programming failures visible' do
      backend = Class.new do
        def retrieve_by_domain(identity:, agent_id:, **)
          error = IOError.new("private data #{identity} #{agent_id}")
          error.instance_variable_set(:@data, 'private record')
          error.set_backtrace(['private/location.rb:1'])
          raise error, cause: RuntimeError.new('private cause')
        end
      end.new
      history = Legion::Extensions::Mesh::Helpers::PreferenceProfile::History.new(
        runner: backend, owner_id: 'user1', agent_id: 'agent-a'
      )
      expect(history).to receive(:handle_exception).with(an_instance_of(IOError), level: :warn, operation: :resolve_preferences) do |error|
        expect(error.message).not_to include('private data', 'user1', 'agent-a')
        expect(error.cause).to be_nil
        expect(error.instance_variables).to be_empty
        expect(error.backtrace).not_to be_empty
        expect(error.backtrace).to all(start_with('history.rb:'))
      end
      expect(history.effective).to eq([])

      def backend.retrieve_by_domain(identity:, agent_id:, **)
        raise ArgumentError, 'invalid storage contract' if identity == 'user1' && agent_id == 'agent-a'
      end
      expect { history.effective }.to raise_error(ArgumentError, 'invalid storage contract')
    end

    it 'propagates frozen storage errors for reads, writes and erasure' do
      memory.reads.freeze
      expect { current }.to raise_error(FrozenError)
      expect { save(value: 'concise') }.to raise_error(FrozenError)
      expect { described_class.clear_preferences!(owner_id: 'user1') }.to raise_error(FrozenError)
      expect(memory.traces).to be_empty
    end

    it 'surfaces failures and never writes after a failed lookup' do
      memory.read_error = :local_store_unavailable
      expect(save(value: 'concise')).to include(stored: false, reason: :local_store_unavailable)
      expect(described_class.clear_preferences!(owner_id: 'user1')).to include(cleared: false, reason: :local_store_unavailable)
      expect(memory.traces).to be_empty
      memory.read_error = nil
      memory.store_error = :local_store_unavailable
      expect(save(value: 'concise')).to include(stored: false, reason: :local_store_unavailable)
      memory.traces << row
      memory.delete_error = true
      expect(described_class.erase_partner!(identity: 'user1')).to include(erased: false, reason: :delete_failed)
    end
  end

  describe '.preference_instructions' do
    it 'generates natural language prompt instructions from profile' do
      profile = {
        verbosity:       :concise,
        tone:            :formal,
        format:          :structured,
        technical_depth: :deep
      }
      instructions = described_class.preference_instructions(profile: profile)
      expect(instructions).to include('brief')
      expect(instructions).to include('formal')
      expect(instructions).to include('implementation')
    end

    it 'returns nil for all-default profile' do
      profile = { verbosity: :normal, tone: :professional, format: :structured, technical_depth: :moderate }
      instructions = described_class.preference_instructions(profile: profile)
      expect(instructions).to be_nil
    end

    it 'renders every supported typed value when explicitly requested and no implicit defaults' do
      Legion::Extensions::Mesh::Helpers::PreferenceProfile::VALID_VALUES.each do |domain, options|
        options.each do |value|
          choice = { domain: domain, value: value, source: :explicit }
          profile = described_class.resolve(owner_id: 'user1', overrides: [choice])
          expected = Legion::Extensions::Mesh::Helpers::PreferenceProfile::INSTRUCTION_MAP.fetch(domain.to_sym).fetch(value)
          expect(described_class.preference_instructions(profile: profile)).to eq(expected)
        end
      end
    end

    it 'preserves an explicitly requested default through storage without rendering other default values' do
      described_class.store_preference(owner_id: 'user1', domain: 'format', value: :structured)
      described_class.store_preference(owner_id: 'user1', domain: 'tone', value: :professional, source: :preference_learning)
      profile = described_class.resolve(owner_id: 'user1')
      expect(described_class.preference_instructions(profile: profile)).to eq('Organize the response into clear bullet points.')
      described_class.clear_preferences!(owner_id: 'user1', source: :explicit)
      expect(described_class.preference_instructions(profile: described_class.resolve(owner_id: 'user1'))).to be_nil
    end
  end

  describe 'source confidence settings' do
    it 'includes observation source' do
      expect(Legion::Extensions::Mesh::Helpers::Policy.preferences[:source_confidence]).to have_key('observation')
      expect(Legion::Extensions::Mesh::Helpers::Policy.preferences[:source_confidence]['observation']).to eq(0.55)
    end

    it 'includes llm_inference source' do
      expect(Legion::Extensions::Mesh::Helpers::Policy.preferences[:source_confidence]).to have_key('llm_inference')
      expect(Legion::Extensions::Mesh::Helpers::Policy.preferences[:source_confidence]['llm_inference']).to eq(0.65)
    end

    it 'maintains descending confidence order for all sources' do
      conf = Legion::Extensions::Mesh::Helpers::Policy.preferences[:source_confidence]
      expect(conf['explicit']).to be > conf['preference_learning']
      expect(conf['preference_learning']).to be > conf['llm_inference']
      expect(conf['llm_inference']).to be > conf['observation']
      expect(conf['observation']).to be > conf['personality']
      expect(conf['personality']).to be > conf['defaults']
    end
  end
end
