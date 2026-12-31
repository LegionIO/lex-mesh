# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/mesh/actors/heartbeat'

RSpec.describe Legion::Extensions::Mesh::Actor::Heartbeat do
  subject(:actor) { described_class.allocate }

  it 'registers the local node once, then advertises its capabilities to gossip and routing' do
    runner = Legion::Extensions::Mesh::Client.new
    config = { extensions: { mesh: { client_name: 'local', capabilities: %w[search search] } } }
    Legion::Settings.with_overlay(config) do
      2.times { expect(runner.public_send(actor.runner_function, **actor.args)).to eq(success: true, alive: true) }
      expect(runner.find_agents(capability: :search)).to eq(success: true, agents: ['local'], count: 1)
      expect(runner.send_message(from: 'peer', to: 'local')[:delivered_to]).to eq(['local'])
      expect(runner).to receive(:publish_gossip_message).with(
        [hash_including(agent_id: 'local', node: 'local', generation: 2, status: :online, capabilities: [:search])]
      )
      expect(runner.publish_gossip).to include(success: true, peers_broadcast: 1)
    end
  end

  it 'does not enroll unknown peer IDs or a blank client name' do
    runner = Legion::Extensions::Mesh::Client.new
    Legion::Settings.with_overlay({ extensions: { mesh: { client_name: '' } } }) do
      expect(runner.public_send(actor.runner_function, **actor.args)).to eq(success: false, error: :not_registered)
    end
    expect(runner.heartbeat(agent_id: 'unknown-peer')).to eq(success: false, error: :not_registered)
    expect(runner.mesh_status[:total]).to eq(0)
  end

  it 'retains an existing registration and isolates standalone clients' do
    runner = Legion::Extensions::Mesh::Client.new
    id = actor.args.fetch(:agent_id)
    runner.register(agent_id: id, capabilities: [:review], endpoint: 'local-endpoint')
    registered = runner.send(:mesh_registry).agents.fetch(id)
    expect(runner.public_send(actor.runner_function, **actor.args)).to eq(success: true, alive: true)
    expect(runner.send(:mesh_registry).agents.fetch(id)).to equal(registered)
    expect(registered).to include(capabilities: [:review], endpoint: 'local-endpoint', generation: 2)
    expect(Legion::Extensions::Mesh::Client.new.mesh_status[:total]).to eq(0)
  end

  it 'does not allow gossip to take the local heartbeat identity' do
    runner = Legion::Extensions::Mesh::Client.new
    id = actor.args.fetch(:agent_id)
    peer = { agent_id: id, node: 'other-node', generation: 99, capabilities: [:foreign] }
    expect(runner.merge_gossip(incoming_peers: [peer], sender: 'other-node')).to include(merged: 0, conflicts: 1)
    expect(runner.public_send(actor.runner_function, **actor.args)).to eq(success: true, alive: true)
    expect(runner.find_agents(capability: :foreign)[:count]).to eq(0)
  end

  describe '#runner_class' do
    it 'returns the Mesh runner module' do
      expect(actor.runner_class).to eq(Legion::Extensions::Mesh::Runners::Mesh)
    end
  end

  describe '#runner_function' do
    it 'returns heartbeat' do
      expect(actor.runner_function).to eq('heartbeat')
    end
  end

  describe '#time' do
    it 'returns 10' do
      expect(actor.time).to eq(10)
    end
  end

  describe '#run_now?' do
    it 'returns true' do
      expect(actor.run_now?).to be true
    end
  end

  describe '#use_runner?' do
    it 'returns false' do
      expect(actor.use_runner?).to be false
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

  describe '#args' do
    it 'uses the live Mesh identity on every heartbeat, including identity changes' do
      expect(actor.args).to eq(agent_id: 'test-agent')
      Legion::Settings.with_overlay({ extensions: { mesh: { client_name: 'updated-agent' } } }) do
        expect(actor.args).to eq(agent_id: 'updated-agent')
      end
      expect(actor.args).to eq(agent_id: 'test-agent')
    end
  end
end
