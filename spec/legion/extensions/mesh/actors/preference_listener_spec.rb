# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/mesh/actors/preference_listener'

RSpec.describe Legion::Extensions::Mesh::Actor::PreferenceListener do
  subject(:actor) { described_class.allocate }

  describe '#runner_class' do
    it 'returns the Preferences runner module' do
      expect(actor.runner_class).to eq(Legion::Extensions::Mesh::Runners::Preferences)
    end
  end

  describe '#runner_function' do
    it 'returns dispatch_preference_message' do
      expect(actor.runner_function).to eq('dispatch_preference_message')
    end
  end

  describe '#check_subtask?' do
    it 'returns false' do
      expect(actor.check_subtask?).to be false
    end
  end

  describe '#generate_task?' do
    it 'returns false' do
      expect(actor.generate_task?).to be false
    end
  end

  describe '#use_runner?' do
    it 'returns false' do
      expect(actor.use_runner?).to be false
    end
  end

  describe '#queue' do
    it 'returns the Preference queue class' do
      expect(actor.queue).to eq(Legion::Extensions::Mesh::Transport::Queues::Preference)
    end
  end

  describe 'hosted callback lifetime' do
    let(:runner) { Legion::Extensions::Mesh::Runners::Preferences }
    let(:received) { [] }

    before do
      allow(Legion::Transport::Exchanges::Agent).to receive(:new).and_return(double('agent exchange'))
      allow(runner).to receive(:transport_connected?).and_return(true)
      allow(runner).to receive(:publish_preference_query).and_return(accepted: true, status: :accepted)
    end

    def listener(**)
      instance = Legion::Settings.with_overlay({ transport: { connected: false } }) { described_class.new }
      channel = double('local receiver', open?: true)
      expect(channel).to receive(:close).once
      queue = double('local queue', channel: channel, tenant_id: nil, bind_routing_key: 'agent.test-agent.preferences', bind: true)
      allow(instance).to receive_messages(enabled?: true, transport_lite_mode?: true)
      instance.instance_variable_set(:@queue, queue)
      instance.instance_variable_set(:@dedicated_channel, channel)
      instance.prepare
      instance
    end

    def issue(label:, **)
      request = runner.query_preferences(target_agent_id: 'peer', callback: ->(_) { received << label })
      { correlation_id: request.fetch(:correlation_id), responding_agent_id: 'peer', profile: { tone: :formal } }
    end

    it 'preserves startup registrations and ignores late cancellation' do
      startup = issue(label: :startup)
      first = listener
      expect(runner.handle_preference_response(**startup)).to eq(success: true, resolved: true)
      old = issue(label: :old)
      replacement = listener
      current = issue(label: :current)
      first.cancel
      expect(runner.handle_preference_response(**old)).to eq(success: true, resolved: true)
      expect(runner.handle_preference_response(**current)).to eq(success: true, resolved: true)
      retired = issue(label: :retired)
      replacement.cancel
      expect(runner.handle_preference_response(**retired)).to eq(success: false, resolved: false)
      expect(received).to eq(%i[startup old current])
    end

    it 'keeps pending callbacks while three pooled workers attach to one client' do
      listeners = []
      Legion::Settings.with_overlay({ extensions: { mesh: { workers: 3 } } }) do
        listeners << listener
        pending = issue(label: :pooled)
        listeners << listener
        listeners << listener
        listeners.pop.cancel

        expect(runner.handle_preference_response(**pending)).to eq(success: true, resolved: true)
        expect(received).to eq([:pooled])
      ensure
        listeners.reverse_each(&:cancel)
      end
    end

    it 'does not restore old registrations after the node changes and returns' do
      old = issue(label: :old)
      Legion::Settings.with_overlay({ extensions: { mesh: { client_name: 'other-node' } } }) do
        expect(runner.handle_preference_response(**old)).to eq(success: false, resolved: false)
      end
      expect(runner.handle_preference_response(**old)).to eq(success: false, resolved: false)
      expect(received).to be_empty
    end

    it 'does not report a pending callback when its listener retired during publication' do
      active = listener
      allow(runner).to receive(:publish_preference_query) do
        active.cancel
        { accepted: true, status: :accepted }
      end
      result = runner.query_preferences(target_agent_id: 'peer', callback: ->(_) { received << :late })
      expect(result).to include(source: :local_default, error: :query_failed)
      expect(received).to be_empty
    end
  end

  it 'binds the real peer queue to the exact preference key before starting the consumer' do
    dead_letters = double('DLX channel', exchange_declare_without_recording_topology: true, queue_declare_without_recording_topology: true,
                                          queue_bind: true, queue_bind_without_recording_topology: true, open?: true, close: true)
    connection = double('receiving connection', open?: true, create_channel: dead_letters, topology_registry: Bunny::TopologyRegistry.new)
    owner = double('declaration owner', connection: connection, queues: {}, exchanges: {})
    connection.instance_variable_set(:@legion_binding_channel, owner)
    allow(dead_letters).to receive(:connection).and_return(connection)
    channel = double('receiving channel', connection: connection, open?: true, active: true, register_queue: true, deregister_queue: true,
                                         record_queue: true, register_exchange: true, record_exchange: true, prefetch: true, basic_cancel: true,
                                         exchange_declare: true, close: true)
    allow(Legion::Transport::Connection).to receive_messages(channel: channel, session: connection)
    key = 'agent.test-agent.preferences'
    expect(channel).to receive(:queue_declare).with(key, hash_including(exclusive: true)).and_return(double('declared', queue: key))
    expect(channel).to receive(:queue_bind).with(key, 'agent', hash_including(routing_key: key)).ordered
    expect(channel).to receive(:basic_consume_with).once.ordered

    Legion::Settings.with_overlay({ transport: { connected: true } }) do
      listener = described_class.new
      listener.prepare
      listener.activate
      listener.cancel
    end
  end

  describe '#enabled?' do
    it 'is enabled with the active transport' do
      Legion::Settings.with_overlay({ transport: { connected: true } }) { expect(actor.enabled?).to be(true) }
    end

    it 'is disabled while the transport is disconnected' do
      Legion::Settings.with_overlay({ transport: { connected: false } }) { expect(actor.enabled?).to be(false) }
    end
    it 'does not declare or consume an anonymous queue when identity is missing' do
      expect(Legion::Extensions::Mesh::Transport::Queues::Preference).not_to receive(:new)
      [nil, '', '   '].each do |name|
        Legion::Settings.with_overlay({ transport: { connected: true }, extensions: { mesh: { client_name: name } } }) do
          listener = described_class.new
          expect(listener.enabled?).to be(false)
          listener.prepare
          listener.activate
          expect(listener.cancel).to be(true)
        end
      end
    end
  end
end
