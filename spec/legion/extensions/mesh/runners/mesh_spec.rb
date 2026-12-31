# frozen_string_literal: true

require 'legion/extensions/mesh/client'

RSpec.describe Legion::Extensions::Mesh::Runners::Mesh do
  let(:client) { Legion::Extensions::Mesh::Client.new }

  describe '#register' do
    it 'registers an agent' do
      result = client.register(agent_id: 'agent-1', capabilities: [:search])
      expect(result[:registered]).to be true
    end
  end

  describe '#unregister' do
    it 'unregisters a known agent' do
      client.register(agent_id: 'agent-1')
      result = client.unregister(agent_id: 'agent-1')
      expect(result[:unregistered]).to be true
    end

    it 'returns error for unknown agent' do
      result = client.unregister(agent_id: 'unknown')
      expect(result[:error]).to eq(:not_found)
    end

    it 'publishes mesh departure signal when transport available' do
      client.register(agent_id: 'agent-1', capabilities: [:search])

      mock_msg = instance_double(Legion::Extensions::Mesh::Transport::Messages::MeshDeparture, publish: nil)
      allow(Legion::Extensions::Mesh::Transport::Messages::MeshDeparture).to receive(:new).and_return(mock_msg)

      Legion::Settings.with_overlay({ transport: { connected: true } }) { client.unregister(agent_id: 'agent-1') }
      expect(mock_msg).to have_received(:publish)
    end

    it 'succeeds without transport available' do
      client.register(agent_id: 'agent-1')
      result = client.unregister(agent_id: 'agent-1')
      expect(result[:unregistered]).to be true
    end
  end

  describe '#send_message' do
    it 'forwards hop counts and refuses delivery at the configured limit' do
      client.register(agent_id: 'agent-1')
      Legion::Settings.with_overlay({ extensions: { mesh: { routing: { max_hops: 1 } } } }) do
        expect(client.send_message(from: 'agent-2', to: 'agent-1', hops: 0)).to include(sent: true, count: 1)
        expect(client.send_message(from: 'agent-2', to: 'agent-1', hops: 1, max_hops: 9)).to include(
          sent: false, error: :max_hops_exceeded, delivered_to: [], count: 0
        )
        expect(client.mesh_status[:message_count]).to eq(1)
        expect { client.send_message(from: 'agent-2', to: 'agent-1', hops: -1) }.to raise_error(ArgumentError, /hops/)
      end
      expect(client.send_message(from: 'agent-2', to: 'agent-1', hops: 1)).to include(sent: true, count: 1)
    end

    it 'sends unicast message' do
      client.register(agent_id: 'agent-1')
      result = client.send_message(from: 'agent-2', to: 'agent-1', payload: { text: 'hello' })
      expect(result[:sent]).to be true
      expect(result[:count]).to eq(1)
    end

    it 'sends multicast by capability' do
      client.register(agent_id: 'agent-1', capabilities: [:search])
      client.register(agent_id: 'agent-2', capabilities: [:search])
      client.register(agent_id: 'agent-3', capabilities: [:compute])
      result = client.send_message(from: 'x', capability: :search, pattern: :multicast)
      expect(result[:count]).to eq(2)
    end

    it 'sends broadcast' do
      client.register(agent_id: 'a1')
      client.register(agent_id: 'a2')
      result = client.send_message(from: 'x', pattern: :broadcast)
      expect(result[:count]).to eq(2)
    end
  end

  describe 'live recipient selection' do
    let(:start) { Time.utc(2026, 1, 1) }
    let(:rejected) { { success: false, sent: false, delivered_to: [], count: 0, error: :no_live_recipient } }

    before { allow(Time).to receive(:now).and_return(start) }

    it 'rejects empty routes without retaining a message or claiming a delivery' do
      expect(client.send_message(from: 'requester', to: 'missing')).to eq(rejected)
      expect(client.send_message(from: 'requester', pattern: :multicast, capability: :review)).to eq(rejected)
      expect(client.send_message(from: 'requester', pattern: :broadcast)).to eq(rejected)
      expect(client.mesh_status[:message_count]).to eq(0)
    end

    it 'uses the same recipients on discovery, direct routes, fanout and recovery' do
      client.register(agent_id: 'first', capabilities: [:review])
      client.register(agent_id: 'second', capabilities: [:review])
      allow(Time).to receive(:now).and_return(start + 31)
      client.heartbeat(agent_id: 'second')
      expect(client.find_agents(capability: nil)).to eq(success: true, agents: [], count: 0)
      expect(client.find_agents(list: 'true')).to eq(success: true, agents: [], count: 0)
      expect(client.find_agents(list: true)).to eq(success: true, agents: ['second'], count: 1)
      expect(client.find_agents(capability: :unknown, list: true)).to eq(success: true, agents: [], count: 0)
      expect(client.find_agents(capability: :review)).to eq(success: true, agents: ['second'], count: 1)
      expect(client.send_message(from: 'requester', to: 'first')).to eq(rejected)
      expect(client.send_message(from: 'requester', pattern: :broadcast)).to include(delivered_to: ['second'], count: 1)
      expect(client.send_message(from: 'requester', capability: :review, pattern: :multicast)).to include(delivered_to: ['second'], count: 1)
      expect(client.mesh_status).to include(online: 1, total: 2, message_count: 2)
      client.heartbeat(agent_id: 'first')
      expect(client.send_message(from: 'requester', to: 'first')).to include(sent: true, delivered_to: ['first'])
      expect(client.find_agents(list: true)[:count]).to eq(2)
    end

    it 'withholds routes and discovery while disabled and preserves registrations for recovery' do
      client.register(agent_id: 'worker', capabilities: [:review])
      Legion::Settings.with_overlay(extensions: { mesh: { enabled: false } }) do
        expect(client.send_message(from: 'requester', to: 'worker')).to eq(rejected)
        expect(client.find_agents(list: true)[:count]).to eq(0)
        expect(client.find_agents(capability: :review)[:count]).to eq(0)
        expect(client.mesh_status).to include(online: 0, total: 1, message_count: 0)
      end
      expect(client.find_agents(list: true)[:agents]).to eq(['worker'])
    end
  end

  describe '#find_agents' do
    it 'finds agents by capability' do
      client.register(agent_id: 'a1', capabilities: [:code_review])
      result = client.find_agents(capability: :code_review)
      expect(result[:count]).to eq(1)
    end
  end

  describe '#mesh_status' do
    it 'returns status' do
      client.register(agent_id: 'a1')
      status = client.mesh_status
      expect(status[:total]).to eq(1)
      expect(status[:online]).to eq(1)
    end
  end

  describe '#expire_silent_agents' do
    it 'returns expired agent count' do
      client.register(agent_id: 'a1')
      result = client.expire_silent_agents
      expect(result[:success]).to be true
      expect(result[:count]).to eq(0)
    end
  end
end
