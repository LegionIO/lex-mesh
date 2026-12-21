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

  it 'binds the real peer queue to the exact preference key before starting the consumer' do
    dead_letters = double('DLX channel', exchange_declare_without_recording_topology: true, queue_declare_without_recording_topology: true,
                                          queue_bind: true, open?: true, close: true)
    connection = double('receiving connection', open?: true, create_channel: dead_letters)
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
