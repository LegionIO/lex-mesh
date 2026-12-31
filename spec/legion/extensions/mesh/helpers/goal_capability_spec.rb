# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/mesh/actors/gossip_listener'

RSpec.describe Legion::Extensions::Mesh::Helpers::Registry, '#goal_capability' do
  let(:rule) { { requester: 'private-agent', node: 'remote', agent_id: 'provider', capability: 'comparison' } }
  let(:request) { rule.slice(:requester, :capability) }
  let(:peer) do
    { agent_id: 'provider', node: 'remote', generation: 1, status: 'online',
      last_seen: Time.now.utc.to_s, capabilities: %w[comparison comparison] }
  end
  let(:runner) { Legion::Extensions::Mesh::Actor::GossipListener.allocate.runner_class }
  let(:registry) { described_class.instance }
  let(:rules) { [rule] }

  around do |example|
    # Unregister now deliberately keeps a bounded record of that generation.
    previous = described_class.instance_variable_get(:@instance)
    described_class.instance_variable_set(:@instance, nil)
    Legion::Settings.with_overlay(extensions: { mesh: { client_name: 'local', goal_providers: rules } }) { example.run }
  ensure
    described_class.instance_variable_set(:@instance, previous)
  end

  def announce(**changes)
    runner.dispatch_gossip_message(type: 'mesh_gossip', sender: 'remote', peers: [peer.merge(changes)])
  end

  it 'uses the live listener across native receivers while isolating standalone clients' do
    expect(registry.goal_capability(**request)).to eq(available: false)
    expect(announce).to include(merged: 1)
    expect(registry.goal_capability(**request)).to eq(available: true, generation: 1)
    expect(Object.new.extend(runner).find_agents(capability: 'comparison')).to eq(success: true, agents: ['provider'], count: 1)
    expect(Legion::Extensions::Mesh::Client.new.find_agents(capability: :comparison)).to eq(success: true, agents: [], count: 0)
    expect(registry.goal_capability(**request, requester: 'other')).to eq(available: false)
    expect(registry.goal_capability(**request, capability: 'draft')).to eq(available: false)
    expect(registry.messages).to be_empty
  end

  context 'without any configured providers' do
    let(:rules) { [] }

    it 'requires an explicit local rule, the matching node and a valid requester' do
      announce
      [[], [rule.merge(node: 'other')], [rule.merge(agent_id: 'other')]].each do |providers|
        Legion::Settings.with_overlay(extensions: { mesh: { goal_providers: providers } }) do
          expect(registry.goal_capability(**request, goal_providers: [rule])).to eq(available: false)
        end
      end
      Legion::Settings.with_overlay(extensions: { mesh: { goal_providers: [rule.except(:requester)] } }) do
        expect { registry.goal_capability(**request) }.to raise_error(ArgumentError, /goal_providers/)
      end
    end
  end

  it 'does not treat local registration, relayed status or stale generations as current providers' do
    registry.register_agent('provider', capabilities: [:comparison], node: 'remote')
    expect(registry.goal_capability(**request)).to eq(available: false)
    expect(announce(generation: 2, status: 'offline')).to include(merged: 1)
    expect(announce).to include(merged: 0)
    expect(registry.goal_capability(**request)).to eq(available: false)
    expect(registry.find_by_capability(:comparison)).to be_empty
    expect(announce(generation: 3)).to include(merged: 1)
    expect(registry.goal_capability(**request)).to eq(available: true, generation: 3)
    expect(announce(generation: 4, capabilities: %w[draft draft])).to include(merged: 1)
    expect(registry.goal_capability(**request)).to eq(available: false)
    expect(registry.find_by_capability(:comparison)).to be_empty
    expect(runner.find_agents(capability: :draft)).to eq(success: true, agents: ['provider'], count: 1)
    expect(announce(generation: 5)).to include(merged: 1)
    expect(runner.find_agents(capability: :draft)).to eq(success: true, agents: [], count: 0)
    expect(registry.goal_capability(**request)).to eq(available: true, generation: 5)
  end

  it 'rejects an offline first announcement and missing, invalid, future or expired heartbeats' do
    announce(status: :offline)
    expect(registry.goal_capability(**request)).to eq(available: false)
    [nil, 'invalid', Time.now.utc + 60, Time.now.utc - 90].each.with_index(2) do |seen_at, generation|
      announce(generation: generation, last_seen: seen_at)
      expect(registry.goal_capability(**request)).to eq(available: false)
      expect(runner.find_agents(capability: :comparison)[:count]).to eq(0)
    end
  end

  it 'retains an online peer but clears omitted capabilities on a newer gossip generation' do
    expect(announce).to include(merged: 1)
    expect(registry.goal_capability(**request)).to eq(available: true, generation: 1)
    replacement = peer.except(:capabilities).merge(generation: 2)
    expect(runner.dispatch_gossip_message(type: 'mesh_gossip', sender: 'remote', peers: [replacement])).to include(merged: 1)
    expect(registry.online_agents).to include(hash_including(agent_id: 'provider', generation: 2, capabilities: []))
    expect(registry.peer_table.get('provider')).to include(generation: 2, capabilities: [])
    expect(runner.find_agents(capability: :comparison)).to eq(success: true, agents: [], count: 0)
    expect(registry.goal_capability(**request)).to eq(available: false)
    expect(announce).to include(merged: 0)
    expect(registry.goal_capability(**request)).to eq(available: false)
    expect(announce(generation: 3)).to include(merged: 1)
    expect(registry.goal_capability(**request)).to eq(available: true, generation: 3)
  end

  it 'rechecks live expiry before the watchdog runs and drops a departed peer' do
    announce
    allow(Time).to receive(:now).and_return(Time.now.utc + 5)
    [{ silence_timeout: 2 }, { gossip: { peer_ttl: 2 } }].each do |settings|
      Legion::Settings.with_overlay(extensions: { mesh: settings }) do
        expect(registry.goal_capability(**request)).to eq(available: false)
        expect(runner.find_agents(capability: :comparison)[:count]).to eq(0)
        expect(registry.online_agents).not_to include(hash_including(agent_id: 'provider'))
      end
    end
    registry.unregister_agent('provider')
    expect(registry.goal_capability(**request)).to eq(available: false)
  end
end
