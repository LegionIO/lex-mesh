# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/mesh/transport/queues/preference'

RSpec.describe Legion::Extensions::Mesh::Transport::Queues::Preference do
  let(:channel) do
    dead_letters = double('DLX channel', exchange_declare_without_recording_topology: true, queue_declare_without_recording_topology: true,
                                          queue_bind: true, queue_bind_without_recording_topology: true, open?: true, close: true)
    connection = double('receiving connection', open?: true, create_channel: dead_letters, topology_registry: Bunny::TopologyRegistry.new)
    owner = double('declaration owner', connection: connection, queues: {}, exchanges: {})
    connection.instance_variable_set(:@legion_binding_channel, owner)
    allow(dead_letters).to receive(:connection).and_return(connection)
    double('receiving channel', connection: connection, open?: true, register_queue: true, record_queue: true)
  end

  before do
    allow(channel).to receive(:queue_declare) do |name, options|
      expect(options).to include(exclusive: true, auto_delete: true)
      double('declared', queue: name)
    end
  end

  it 'uses an explicit agent ID for both the declared name and exact routing key' do
    queue = described_class.new(agent_id: 'worker-1', channel: channel)
    expect(queue.name).to eq('agent.worker-1.preferences')
    expect(queue.queue_name).to eq(queue.name)
    expect(queue.bind_routing_key).to eq(queue.name)
  end

  it 'binds each declaration to its own live Mesh identity across settings changes' do
    queue = described_class.new(channel: channel)
    expect(queue.name).to eq('agent.test-agent.preferences')
    Legion::Settings.with_overlay({ extensions: { mesh: { client_name: 'my-agent' } } }) do
      updated = described_class.new(channel: channel)
      expect(updated.name).to eq('agent.my-agent.preferences')
      expect(updated.queue_name).to eq(updated.name)
      expect(updated.bind_routing_key).to eq(updated.name)
      expect(queue.bind_routing_key).to eq(queue.name)
    end
  end

  it 'rejects a missing queue identity before declaring anything' do
    Legion::Settings.with_overlay({ extensions: { mesh: { client_name: nil } } }) do
      expect(channel).not_to receive(:queue_declare)
      expect { described_class.new(channel: channel) }.to raise_error(ArgumentError, /identity/)
    end
  end
end
