# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Gossip runner methods' do
  subject { Legion::Extensions::Mesh::Client.new }

  around do |example|
    Legion::Settings.with_overlay({ extensions: { mesh: { client_name: 'local-node' } } }) { example.run }
  end

  describe '#merge_gossip' do
    it 'adds unknown agents from incoming gossip' do
      incoming = [
        { agent_id: 'remote-1', capabilities: [:test], node: 'node-02',
          source: :native, status: :online, generation: 5,
          last_seen: Time.now.utc.to_s, registered_at: Time.now.utc.to_s }
      ]
      result = subject.merge_gossip(incoming_peers: incoming, sender: 'node-02')
      expect(result[:success]).to be true
      expect(result[:merged]).to eq(1)
    end

    it 'updates agents with higher generation' do
      registry = subject.send(:mesh_registry)
      registry.register_agent('agent-1', capabilities: [:old], node: 'node-01')

      incoming = [
        { agent_id: 'agent-1', capabilities: [:updated], node: 'node-01',
          source: :native, status: :online, generation: 99,
          last_seen: Time.now.utc.to_s, registered_at: Time.now.utc.to_s }
      ]
      result = subject.merge_gossip(incoming_peers: incoming, sender: 'node-01')
      expect(result[:merged]).to eq(1)
      expect(registry.agents['agent-1'][:generation]).to eq(99)
    end

    it 'skips agents from local node' do
      local_name = 'local-node'

      incoming = [
        { agent_id: 'local-agent', node: local_name, generation: 1 }
      ]
      result = subject.merge_gossip(incoming_peers: incoming, sender: 'other-node')
      expect(result[:merged]).to eq(0)
    end

    it 'ignores agents with lower or equal generation' do
      registry = subject.send(:mesh_registry)
      registry.register_agent('agent-1', capabilities: [:test], node: 'node-01')
      # generation is 1 after register

      incoming = [
        { agent_id: 'agent-1', capabilities: [:test], node: 'node-01',
          generation: 1, source: :native, status: :online }
      ]
      result = subject.merge_gossip(incoming_peers: incoming, sender: 'node-02')
      expect(result[:merged]).to eq(0)
    end

    context 'split-brain detection' do
      before do
        allow(subject).to receive(:publish_mesh_conflict)
      end

      it 'detects a conflict when incoming peers claim the local node from a different sender' do
        incoming = [
          { agent_id: 'local-agent', node: 'local-node', generation: 1 }
        ]
        result = subject.merge_gossip(incoming_peers: incoming, sender: 'other-node')
        expect(result[:conflicts]).to eq(1)
      end

      it 'ignores copies of a local registration relayed by another node and still learns its peers' do
        registry = subject.send(:mesh_registry)
        registry.register_agent('local-node', node: 'local-node', capabilities: [:review])
        original = registry.agents.fetch('local-node').dup
        relay = original.transform_keys(&:to_s)
        peer = { agent_id: 'another', node: 'other-node', generation: 1 }

        result = subject.dispatch_gossip_message(type: 'mesh_gossip', sender: 'other-node', peers: [relay, peer])
        expect(result).to include(success: true, merged: 1, conflicts: 0)
        expect(registry.agents.fetch('local-node')).to eq(original)
        expect(subject.send(:peer_table).get('local-node')).to be_nil
        expect(subject).not_to have_received(:publish_mesh_conflict)
      end

      it 'ignores a delayed relay after a local heartbeat without refreshing the local record' do
        registry = subject.send(:mesh_registry)
        registry.register_agent('local-agent', node: 'local-node')
        old = registry.agents.fetch('local-agent').dup
        registry.heartbeat('local-agent')
        current = registry.agents.fetch('local-agent').dup

        expect(subject.merge_gossip(incoming_peers: [old], sender: 'relay')).to include(merged: 0, conflicts: 0)
        expect(registry.agents.fetch('local-agent')).to eq(current)
        expect(subject).not_to have_received(:publish_mesh_conflict)
      end

      it 'still rejects another owner and a newer claim for a local registration' do
        registry = subject.send(:mesh_registry)
        registry.register_agent('local-node', node: 'local-node')
        before = registry.agents.fetch('local-node').dup
        [before.merge(node: 'other-node'), before.merge(generation: 2)].each do |claim|
          expect(subject.merge_gossip(incoming_peers: [claim], sender: 'other-node')).to include(merged: 0, conflicts: 1)
        end
        expect(subject).to have_received(:publish_mesh_conflict).twice
        expect(registry.agents.fetch('local-node')).to eq(before)
      end

      it 'ignores an old generation counter relayed after the local process restarted' do
        registry = subject.send(:mesh_registry)
        registry.register_agent('local-node', node: 'local-node')
        current = registry.agents.fetch('local-node').dup
        old = current.merge(generation: 72, last_seen: (current[:registered_at] - 60).to_s)

        expect(subject.merge_gossip(incoming_peers: [old], sender: 'relay')).to include(merged: 0, conflicts: 0)
        expect(registry.agents.fetch('local-node')).to eq(current)
        expect(subject).not_to have_received(:publish_mesh_conflict)
      end

      it 'publishes MeshConflict when split-brain is detected' do
        incoming = [
          { agent_id: 'local-agent', node: 'local-node', generation: 1 }
        ]
        subject.merge_gossip(incoming_peers: incoming, sender: 'other-node')
        expect(subject).to have_received(:publish_mesh_conflict).with(
          local_node:       'local-node',
          conflicting_node: 'other-node',
          conflict_agents:  ['local-agent']
        )
      end

      it 'does not publish MeshConflict when sender is the local node' do
        incoming = [
          { agent_id: 'local-agent', node: 'local-node', generation: 1 }
        ]
        subject.merge_gossip(incoming_peers: incoming, sender: 'local-node')
        expect(subject).not_to have_received(:publish_mesh_conflict)
      end

      it 'reports zero conflicts when no peers claim the local node' do
        incoming = [
          { agent_id: 'remote-agent', node: 'remote-node', generation: 1 }
        ]
        result = subject.merge_gossip(incoming_peers: incoming, sender: 'remote-node')
        expect(result[:conflicts]).to eq(0)
      end
    end
  end

  describe '#publish_gossip' do
    it 'reads the configured message limit and sender from the same Mesh namespace as the heartbeat' do
      subject.register(agent_id: 'first')
      subject.register(agent_id: 'second')
      message = instance_double(Legion::Extensions::Mesh::Transport::Messages::Gossip, publish: nil)
      expect(Legion::Extensions::Mesh::Transport::Messages::Gossip).to receive(:new)
        .with(hash_including(sender: 'local-node', peers: [hash_including(agent_id: 'first')])).and_return(message)
      Legion::Settings.with_overlay({ transport: { connected: true }, extensions: { mesh: { gossip: { max_peers_per_message: 1 } } } }) do
        expect(subject.publish_gossip).to include(success: true, peers_broadcast: 1)
      end
    end

    it 'expires remote peers under a shorter live TTL without removing a local registration' do
      subject.heartbeat(agent_id: 'local-node')
      peers = [{ agent_id: 'peer', node: 'remote', generation: 1 }, { agent_id: 'local-node', node: 'local-node', generation: 1 }]
      expect(subject.merge_gossip(incoming_peers: peers, sender: 'remote')).to include(merged: 1, conflicts: 0)
      allow(Time).to receive(:now).and_return(Time.now + 5)
      expect(subject.publish_gossip[:peers_broadcast]).to eq(2)
      Legion::Settings.with_overlay({ extensions: { mesh: { gossip: { peer_ttl: 0 } } } }) do
        expect(subject.publish_gossip[:peers_broadcast]).to eq(1)
      end
      expect(subject.heartbeat(agent_id: 'peer')).to eq(success: false, error: :not_registered)
      expect(subject.heartbeat(agent_id: 'local-node')).to eq(success: true, alive: true)
    end

    it 'returns success with peer count' do
      allow(subject).to receive(:publish_gossip_message)
      result = subject.publish_gossip
      expect(result[:success]).to be true
      expect(result[:peers_broadcast]).to be_a(Integer)
    end
  end
end
