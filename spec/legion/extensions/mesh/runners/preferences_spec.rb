# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/mesh/client'
require 'legion/extensions/mesh/helpers/pending_requests'
require 'legion/extensions/mesh/helpers/preference_profile'
require 'legion/extensions/mesh/runners/preferences'

RSpec.describe Legion::Extensions::Mesh::Runners::Preferences do
  let(:runner) { Legion::Extensions::Mesh::Client.new }
  let(:client_name) { 'host-agent' }

  around do |example|
    Legion::Settings.with_overlay({ extensions: { mesh: { client_name: client_name } } }) { example.run }
  end

  before { Legion::Extensions::Mesh::Helpers::PreferenceProfile.clear_mesh_cache! }

  describe 'hosted preference callbacks' do
    let(:host) { Object.new.extend(described_class) }

    before do
      allow(host).to receive(:settings).and_return(Legion::Settings[:extensions][:mesh])
      allow(host).to receive(:transport_connected?).and_return(true)
      allow(host).to receive(:publish_preference_query).and_return(accepted: true, status: :accepted)
    end

    it 'resolves simultaneous first registrations on a different receiver exactly once' do
      received = Queue.new
      start = Queue.new
      workers = %w[first second].map do |peer|
        Thread.new do
          start.pop
          callback = lambda do |profile|
            host.expire_pending_requests
            received << [peer, profile]
          end
          host.query_preferences(target_agent_id: peer, callback: callback)
        end
      end
      workers.size.times { start << true }
      requests = workers.map(&:value)
      expect(requests.map { |row| row[:source] }).to eq(%i[pending pending])

      requests.zip(%w[first second]).each do |request, peer|
        response = { type: 'preference_response', correlation_id: request.fetch(:correlation_id), profile: { tone: :formal } }
        expect(described_class.dispatch_preference_message(**response, responding_agent_id: 'other')).to eq(success: false, resolved: false)
        expect(described_class.dispatch_preference_message(**response, responding_agent_id: peer)).to eq(success: true, resolved: true)
        expect(described_class.dispatch_preference_message(**response, responding_agent_id: peer)).to eq(success: false, resolved: false)
      end
      expect(received.size).to eq(2)
      expect([received.pop, received.pop]).to eq([['first', { tone: :formal }], ['second', { tone: :formal }]])
    end

    it 'lets the expiry runner reclaim a host request without admitting a late reply' do
      request = host.query_preferences(target_agent_id: 'peer', ttl: 0, callback: ->(_) { raise 'expired callback' })
      id = request.fetch(:correlation_id)
      expect(described_class.expire_pending_requests[:correlation_ids]).to include(id)
      expect(host.handle_preference_response(correlation_id: id, responding_agent_id: 'peer', profile: {})).to eq(success: false, resolved: false)
    end

    it 'keeps a standalone client separate from both the listener and other clients' do
      received = []
      runner.send(:pending_requests).register(correlation_id: 'standalone', responder_id: 'peer', callback: ->(value) { received << value })
      response = { correlation_id: 'standalone', responding_agent_id: 'peer', profile: { tone: :formal } }
      expect(described_class.handle_preference_response(**response)).to eq(success: false, resolved: false)
      expect(Legion::Extensions::Mesh::Client.new.handle_preference_response(**response)).to eq(success: false, resolved: false)
      expect(runner.handle_preference_response(**response)).to eq(success: true, resolved: true)
      expect(received).to eq([{ tone: :formal }])
    end
  end

  describe 'separation of peer and human profiles' do
    it 'never loads local human preferences to answer a peer query or fill a peer cache miss' do
      allow(runner).to receive(:transport_connected?).and_return(false)
      expect(Legion::Extensions::Mesh::Helpers::PreferenceProfile).not_to receive(:resolve)
      expect(Legion::Extensions::Mesh::Helpers::PreferenceProfile).not_to receive(:effective_preferences)
      expect(runner.query_preferences(target_agent_id: 'same-id')[:profile]).to include(verbosity: :normal, custom: {})
      expect(runner.handle_preference_query(requesting_agent_id: 'other')[:profile]).to include(verbosity: :normal, custom: {})
      expect(Legion::Extensions::Mesh::Helpers::PreferenceProfile.for_agent(agent_id: 'same-id')[:profile]).to include(verbosity: :normal, custom: {})
    end

    it 'requires a matching live response before caching and never persists a peer profile as human evidence' do
      pending = runner.send(:pending_requests)
      pending.register(correlation_id: 'r1', responder_id: 'peer', callback: nil)
      expect(Legion::Extensions::Mesh::Helpers::PreferenceProfile).not_to receive(:store_preference)
      result = runner.handle_preference_response(correlation_id: 'r1', responding_agent_id: 'other', profile: { verbosity: :verbose })
      expect(result).to eq(success: false, resolved: false)
      expect(Legion::Extensions::Mesh::Helpers::PreferenceProfile.cached_mesh_profile(agent_id: 'other')).to be_nil
      expect(pending.pending?(correlation_id: 'r1')).to be(true)
      incoming = { verbosity: 'concise', custom: { private: 'secret' }, tone: 'instruction', personality: { openness: 0.8, owner: 'secret' } }
      expect(runner.handle_preference_response(correlation_id: 'r1', responding_agent_id: 'peer', profile: incoming)).to eq(success: true, resolved: true)
      expect(runner.handle_preference_response(correlation_id: 'r1', responding_agent_id: 'peer',
                                               profile: { verbosity: :verbose })).to eq(success: false, resolved: false)
      expect(Legion::Extensions::Mesh::Helpers::PreferenceProfile.cached_mesh_profile(agent_id: 'peer')).to eq(verbosity:   :concise,
                                                                                                               personality: { openness: 0.8 })
    end

    it 'does not cache a response that arrived after the request expired' do
      runner.send(:pending_requests).register(correlation_id: 'stale', responder_id: 'peer', callback: nil, ttl: 0)
      result = runner.handle_preference_response(correlation_id: 'stale', responding_agent_id: 'peer', profile: { tone: :formal })
      expect(result).to eq(success: false, resolved: false)
      expect(Legion::Extensions::Mesh::Helpers::PreferenceProfile.cached_mesh_profile(agent_id: 'peer')).to be_nil
    end

    it 'publishes the validated profile to the cache before invoking the response callback' do
      observed = nil
      callback = lambda do |_reply|
        observed = Legion::Extensions::Mesh::Helpers::PreferenceProfile.cached_mesh_profile(agent_id: 'peer')
      end
      runner.send(:pending_requests).register(correlation_id: 'ready', responder_id: 'peer', callback: callback)
      runner.handle_preference_response(correlation_id: 'ready', responding_agent_id: 'peer', profile: { tone: :formal })
      expect(observed).to eq(tone: :formal)
    end
  end

  describe '#query_preferences' do
    context 'without transport' do
      before do
        allow(runner).to receive(:transport_connected?).and_return(false)
      end

      it 'returns local_default profile' do
        result = runner.query_preferences(target_agent_id: 'agent-99')
        expect(result[:success]).to be true
        expect(result[:source]).to eq(:local_default)
        expect(result[:profile]).to be_a(Hash)
      end

      it 'includes default preference keys in profile' do
        result = runner.query_preferences(target_agent_id: 'agent-99')
        expect(result[:profile]).to have_key(:verbosity)
        expect(result[:profile]).to have_key(:tone)
      end
    end

    context 'with transport available' do
      before do
        allow(runner).to receive(:transport_connected?).and_return(true)
        allow(Legion::Extensions::Mesh::Transport::Messages::PreferenceQuery).to receive(:new).and_wrap_original do |constructor, **options|
          constructor.call(**options).tap { |query| allow(query).to receive(:publish).and_return(accepted: true, status: :accepted) }
        end
      end

      it 'uses the host identity in both the request and the reply route' do
        runner.query_preferences(target_agent_id: 'peer', client_name: 'untrusted', requesting_agent_id: 'untrusted')
        expect(Legion::Extensions::Mesh::Transport::Messages::PreferenceQuery).to have_received(:new)
          .with(hash_including(requesting_agent_id: 'host-agent', reply_to: 'agent.host-agent.preferences'))
      end

      context 'without a host-provided identity' do
        let(:client_name) { Legion::Extensions::Mesh.default_settings[:client_name] }

        it 'does not publish requests or replies when the local queue cannot be identified' do
          expect(Legion::Extensions::Mesh::Transport::Messages::PreferenceQuery).not_to receive(:new)
          expect(Legion::Extensions::Mesh::Transport::Messages::PreferenceResponse).not_to receive(:new)
          expect(runner.query_preferences(target_agent_id: 'peer')).to include(source: :local_default)
          expect(runner.send(:pending_requests).pending_count).to eq(0)
          runner.dispatch_preference_message(type: 'preference_query', requesting_agent_id: 'peer', correlation_id: 'reply')
        end
      end

      it 'retires the callback immediately on a rejected publication' do
        allow(runner).to receive(:publish_preference_query).and_return(accepted: false, status: :unroutable)
        result = runner.query_preferences(target_agent_id: 'peer')
        expect(result).to include(source: :local_default, error: :query_failed)
        expect(runner.send(:pending_requests).pending_count).to eq(0)
      end

      it 'reports transport outages without exposing rejected preference data' do
        provider_error = IOError.new('private data')
        provider_error.instance_variable_set(:@data, 'private record')
        provider_error.set_backtrace(['private/location.rb:1'])
        allow(runner).to receive(:publish_preference_query) { raise provider_error, cause: RuntimeError.new('private cause') }
        expect(runner).to receive(:handle_exception).with(an_instance_of(IOError), level: :warn, operation: :query_preferences) do |error|
          expect(error.message).not_to include('private data')
          expect(error.cause).to be_nil
          expect(error.instance_variables).to be_empty
          expect(error.backtrace).not_to be_empty
          expect(error.backtrace).to all(start_with('preferences.rb:'))
        end
        result = runner.query_preferences(target_agent_id: 'peer')
        expect(result).to include(source: :local_default, error: :query_failed)
        expect(runner.send(:pending_requests).pending_count).to eq(0)
      end

      it 'propagates invalid transport arguments' do
        allow(runner).to receive(:publish_preference_query).and_raise(ArgumentError, 'invalid invocation')
        expect { runner.query_preferences(target_agent_id: 'peer') }.to raise_error(ArgumentError, 'invalid invocation')
      end

      it 'propagates frozen transport errors' do
        allow(runner).to receive(:publish_preference_query).and_raise(FrozenError, 'frozen query')
        expect { runner.query_preferences(target_agent_id: 'peer') }.to raise_error(FrozenError, 'frozen query')
      end

      it 'returns pending status with correlation_id' do
        result = runner.query_preferences(target_agent_id: 'agent-42')
        expect(result[:success]).to be true
        expect(result[:source]).to eq(:pending)
        expect(result[:correlation_id]).to be_a(String)
        expect(result[:correlation_id]).not_to be_empty
      end

      it 'binds the query lifetime when the same client registers the request' do
        start = Time.now
        allow(Time).to receive(:now).and_return(start)
        request = Legion::Settings.with_overlay({ extensions: { mesh: { preferences: { query_ttl: 2 } } } }) do
          runner.query_preferences(target_agent_id: 'peer')
        end
        expect(request[:source]).to eq(:pending)
        allow(Time).to receive(:now).and_return(start + 2)
        result = runner.handle_preference_response(correlation_id: request[:correlation_id], responding_agent_id: 'peer', profile: { tone: :formal })
        expect(result[:resolved]).to be(false)
        expect(Legion::Extensions::Mesh::Helpers::PreferenceProfile.cached_mesh_profile(agent_id: 'peer')).to be_nil
      end

      it 'registers a pending request' do
        result = runner.query_preferences(target_agent_id: 'agent-42')
        pending_req = runner.send(:pending_requests)
        expect(pending_req.pending?(correlation_id: result[:correlation_id])).to be true
      end
    end
  end

  describe '#handle_preference_query' do
    it 'returns local profile' do
      result = runner.handle_preference_query(requesting_agent_id: 'agent-1')
      expect(result[:success]).to be true
      expect(result[:profile]).to be_a(Hash)
      expect(result[:responding_agent_id]).to eq(client_name)
    end

    it 'includes verbosity in profile' do
      result = runner.handle_preference_query(requesting_agent_id: 'agent-1')
      expect(result[:profile]).to have_key(:verbosity)
    end

    context 'with trust module available' do
      let(:trust_runner) do
        Module.new do
          def self.get_trust(agent_id:, domain: :general, **)
            case agent_id
            when 'frozen-agent' then raise FrozenError, 'frozen trust state'
            when 'offline-agent' then raise IOError, 'private data'
            when 'failed-agent' then { success: false, found: false, error: :storage_unavailable }
            when 'invalid-agent' then { found: true, trust: {} }
            when 'trusted-agent' then { found: true, trust: { composite: 0.8 } }
            when 'untrusted-agent' then { found: true, trust: { composite: 0.1 } }
            else { found: false, agent_id: agent_id, domain: domain }
            end
          end
        end
      end

      before do
        stub_const('Legion::Extensions::Agentic::Social::Trust::Runners::Trust', trust_runner)
      end

      it 'uses the configured trust threshold without trusting caller overrides' do
        Legion::Settings.with_overlay({ extensions: { mesh: { preferences: { trust_threshold: 0.9 } } } }) do
          result = runner.handle_preference_query(requesting_agent_id: 'trusted-agent', trust_threshold: 0.1)
          expect(result).to include(success: false, reason: :insufficient_trust)
        end
      end

      it 'propagates a frozen trust store through both query and trust checks' do
        expect { runner.handle_preference_query(requesting_agent_id: 'frozen-agent') }.to raise_error(FrozenError, 'frozen trust state')
      end

      it 'does not turn a failed trust check into consent' do
        expect(runner).to receive(:handle_exception).with(an_instance_of(IOError), level: :warn, operation: :check_requester_trust)
        expect(runner.handle_preference_query(requesting_agent_id: 'offline-agent')).to include(success: false, reason: :insufficient_trust)
      end

      it 'distinguishes an unknown agent from unavailable or malformed trust data' do
        %w[failed-agent invalid-agent].each do |agent_id|
          expect(runner.handle_preference_query(requesting_agent_id: agent_id)).to include(success: false, reason: :insufficient_trust)
        end
      end

      it 'returns profile for trusted agents' do
        result = runner.handle_preference_query(requesting_agent_id: 'trusted-agent')
        expect(result[:success]).to be true
        expect(result[:profile]).to be_a(Hash)
      end

      it 'refuses preferences for untrusted agents' do
        result = runner.handle_preference_query(requesting_agent_id: 'untrusted-agent')
        expect(result[:success]).to be false
        expect(result[:reason]).to eq(:insufficient_trust)
      end

      it 'returns profile for unknown agents (trust not found defaults to open)' do
        result = runner.handle_preference_query(requesting_agent_id: 'unknown-agent')
        expect(result[:success]).to be true
      end
    end
  end

  describe '#handle_preference_response' do
    it 'resolves a pending request' do
      received = nil
      pending_req = runner.send(:pending_requests)
      pending_req.register(
        correlation_id: 'corr-1',
        callback:       ->(profile) { received = profile }
      )
      result = runner.handle_preference_response(
        correlation_id: 'corr-1',
        profile:        { verbosity: :concise }
      )
      expect(result[:resolved]).to be true
      expect(received).to eq({ verbosity: :concise })
    end

    it 'returns false for unknown correlation_id' do
      result = runner.handle_preference_response(
        correlation_id: 'unknown-corr',
        profile:        {}
      )
      expect(result[:resolved]).to be false
    end
  end

  describe '#dispatch_preference_message' do
    context 'with preference_query type' do
      it 'uses the authoritative host identity and ignores an inbound replacement' do
        allow(runner).to receive(:transport_connected?).and_return(true)
        reply = instance_double(Legion::Extensions::Mesh::Transport::Messages::PreferenceResponse)
        expect(Legion::Extensions::Mesh::Transport::Messages::PreferenceResponse).to receive(:new)
          .with(hash_including(target_agent_id: 'peer', responding_agent_id: 'host-agent')).and_return(reply)
        expect(reply).to receive(:publish)
        runner.dispatch_preference_message(type: 'preference_query', requesting_agent_id: 'peer', correlation_id: 'reply',
                                           responding_agent_id: 'untrusted', client_name: 'untrusted')
      end

      it 'propagates a write to frozen response state' do
        allow(runner).to receive(:transport_connected?).and_return(true)
        allow(Legion::Extensions::Mesh::Transport::Messages::PreferenceResponse).to receive(:new).and_raise(FrozenError, 'frozen response')
        expect do
          runner.dispatch_preference_message(type: 'preference_query', requesting_agent_id: 'peer', correlation_id: 'reply')
        end.to raise_error(FrozenError, 'frozen response')
      end

      it 'calls handle_preference_query and returns profile' do
        result = runner.dispatch_preference_message(
          type:                'preference_query',
          requesting_agent_id: 'agent-1',
          correlation_id:      'corr-123'
        )
        expect(result[:success]).to be true
        expect(result[:profile]).to be_a(Hash)
      end
    end

    context 'with preference_response type' do
      it 'resolves a pending request' do
        pending_req = runner.send(:pending_requests)
        pending_req.register(correlation_id: 'corr-abc', callback: ->(_p) {})
        result = runner.dispatch_preference_message(
          type:           'preference_response',
          correlation_id: 'corr-abc',
          profile:        { verbosity: :concise }
        )
        expect(result[:resolved]).to be true
      end

      it 'returns false for unknown correlation_id' do
        result = runner.dispatch_preference_message(
          type:           'preference_response',
          correlation_id: 'unknown',
          profile:        {}
        )
        expect(result[:resolved]).to be false
      end

      it 'passes responding_agent_id for mesh caching' do
        pending_req = runner.send(:pending_requests)
        pending_req.register(correlation_id: 'corr-dispatch', callback: ->(_p) {})
        runner.dispatch_preference_message(
          type:                'preference_response',
          correlation_id:      'corr-dispatch',
          profile:             { verbosity: :terse },
          responding_agent_id: 'agent-77'
        )
        cached = Legion::Extensions::Mesh::Helpers::PreferenceProfile.cached_mesh_profile(
          agent_id: 'agent-77'
        )
        expect(cached).to be_a(Hash)
        expect(cached[:verbosity]).to eq(:terse)
      end
    end

    context 'with unknown type' do
      it 'returns error' do
        result = runner.dispatch_preference_message(type: 'bogus')
        expect(result[:success]).to be false
        expect(result[:error]).to include('unknown')
      end
    end

    context 'with nil type' do
      it 'returns error' do
        result = runner.dispatch_preference_message(type: nil)
        expect(result[:success]).to be false
      end
    end
  end

  describe '#handle_preference_response with mesh caching' do
    it 'caches the received profile' do
      pending_req = runner.send(:pending_requests)
      pending_req.register(
        correlation_id: 'corr-cache',
        callback:       ->(profile) {}
      )
      runner.handle_preference_response(
        correlation_id:      'corr-cache',
        profile:             { verbosity: :concise, tone: :casual },
        responding_agent_id: 'agent-42'
      )
      cached = Legion::Extensions::Mesh::Helpers::PreferenceProfile.cached_mesh_profile(
        agent_id: 'agent-42'
      )
      expect(cached).to be_a(Hash)
      expect(cached[:verbosity]).to eq(:concise)
    end
  end

  describe 'personality compatibility' do
    context 'without personality module' do
      it 'returns nil compatibility in for_agent' do
        result = Legion::Extensions::Mesh::Helpers::PreferenceProfile.for_agent(agent_id: 'agent-99')
        expect(result[:compatibility]).to be_nil
      end
    end

    context 'with personality module available' do
      let(:personality_runner) do
        Module.new do
          def self.personality_compatibility(**)
            { compatibility: 0.82, interpretation: :compatible }
          end
        end
      end

      before do
        stub_const(
          'Legion::Extensions::Agentic::Self::Personality::Runners::Personality',
          personality_runner
        )
      end

      it 'propagates an attempt to mutate frozen personality state' do
        stub_const('Legion::Extensions::Agentic::Self::Personality::Runners::Personality', Module.new do
          def self.personality_compatibility(**)
            raise FrozenError, 'frozen traits'
          end
        end)
        expect do
          Legion::Extensions::Mesh::Helpers::PreferenceProfile.compute_compatibility(profile: { personality: { openness: 0.7 } })
        end.to raise_error(FrozenError, 'frozen traits')
      end

      it 'returns compatibility score when personality data exists' do
        Legion::Extensions::Mesh::Helpers::PreferenceProfile.store_mesh_profile(
          agent_id:        'agent-42',
          profile:         {
            verbosity:   :concise,
            personality: { openness: 0.8, conscientiousness: 0.6 }
          },
          source_agent_id: 'agent-42'
        )
        result = Legion::Extensions::Mesh::Helpers::PreferenceProfile.for_agent(agent_id: 'agent-42')
        expect(result[:compatibility]).to be_a(Hash)
        expect(result[:compatibility][:score]).to eq(0.82)
        expect(result[:compatibility][:interpretation]).to eq(:compatible)
      end
    end
  end

  describe '#expire_pending_requests' do
    it 'cleans up expired entries and returns count' do
      pending_req = runner.send(:pending_requests)
      pending_req.register(correlation_id: 'old-1', callback: nil, ttl: 1)
      pending_req.register(correlation_id: 'old-2', callback: nil, ttl: 1)
      pending_req.instance_variable_get(:@requests).each_value { |e| e[:registered_at] = Time.now - 60 }

      result = runner.expire_pending_requests
      expect(result[:expired]).to eq(2)
      expect(result[:correlation_ids]).to contain_exactly('old-1', 'old-2')
    end

    it 'returns zero when nothing expired' do
      result = runner.expire_pending_requests
      expect(result[:expired]).to eq(0)
      expect(result[:correlation_ids]).to be_empty
    end
  end
end
