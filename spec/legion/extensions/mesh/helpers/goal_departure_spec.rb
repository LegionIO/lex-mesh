# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Mesh::Helpers::Registry, '#goal_departure' do
  let(:client) { Legion::Extensions::Mesh::Client.new }
  let(:registry) { client.send(:mesh_registry) }
  let(:rule) { { requester: 'planner', capability: 'comparison', agent_id: 'reviewer', node: 'peer' } }
  let(:query) { rule.slice(:requester, :capability) }
  let(:policy) { { client_name: 'local', goal_providers: [rule], silence_timeout: 3, gossip: { peer_ttl: 8, max_peers_per_message: 2 } } }
  let(:start) { Time.utc(2026, 12, 23) }
  let(:sent) { [] }

  around do |example|
    Legion::Settings.with_overlay(extensions: { mesh: policy }) { example.run }
  end

  before do
    at_second(seconds: 0)
    allow(client).to receive(:transport_connected?).and_return(true)
    allow(client).to receive(:publish_gossip_message)
    allow(Legion::Extensions::Mesh::Transport::Messages::MeshDeparture).to receive(:new).and_wrap_original do |constructor, **fields|
      message = constructor.call(**fields)
      allow(message).to receive(:publish) do
        expect(registry.instance_variable_get(:@membership_lock)).not_to be_mon_owned
        sent << Legion::JSON.load(message.encode_message)
        { accepted: true, status: :accepted }
      end
      message
    end
  end

  def at_second(seconds:, **)
    allow(Time).to receive(:now).and_return(start + seconds)
  end

  def announce(**fields)
    record = { agent_id: 'reviewer', node: 'peer', generation: 7, status: 'online', capabilities: %w[comparison other],
               registered_at: start.iso8601(9), last_seen: Time.now.utc.iso8601(9) }.merge(fields)
    client.merge_gossip(incoming_peers: [record], sender: 'peer')[:merged]
  end

  it 'keeps a brief silence reversible and expires one observed generation outside the membership monitor' do
    expect(announce).to eq(1)
    at_second(seconds: 4)
    expect(client.expire_silent_agents[:expired]).to eq(['reviewer'])
    expect(registry.goal_capability(**query)).to eq(available: false)
    expect(registry.goal_departure(**query)).to be_nil
    expect(sent).to be_empty

    expect(announce(generation: 8)).to eq(1)
    at_second(seconds: 9)
    client.publish_gossip
    expect(sent).to be_empty
    at_second(seconds: 13)
    2.times { client.publish_gossip }
    expect(client.unregister(agent_id: 'reviewer')).to eq(success: false, error: :not_found)
    expect(sent.size).to eq(1)
    expect(sent.first).to include(type: 'mesh_departure', version: 1, node: 'peer', agent_id: 'reviewer', generation: 8,
                                  reason: 'expired', capabilities: %w[comparison other], departed_at: a_kind_of(String))
    risk = registry.goal_departure(**query)
    expect(risk).to eq(sent.first.slice(:version, :node, :agent_id, :generation, :reason, :transition_id).merge(capability: 'comparison'))
    expect(risk[:transition_id]).to match(/\A[0-9a-f]{64}\z/)
    expect(risk).to be_frozen
    expect(risk.values).to all(be_frozen)
    expect(registry.goal_departure(**query)).to eq(risk)
    expect(registry.messages).to be_empty
  end

  it 'preserves a live departure signal across newer non-live gossip in the same lifetime' do
    expect(announce).to eq(1)
    expect(announce(generation: 8, status: 'offline', capabilities: ['comparison'])).to eq(1)
    expect(registry.goal_capability(**query)).to eq(available: false)

    at_second(seconds: 13)
    client.publish_gossip

    expect(sent).to contain_exactly(hash_including(type: 'mesh_departure', generation: 8, reason: 'expired',
                                                   capabilities: %w[comparison other]))
    expect(registry.goal_departure(**query)).to include(generation: 8, reason: 'expired')
  end

  it 'does not let an old generation displace a restarted daemon or a valid rejoin' do
    announce
    client.unregister(agent_id: 'reviewer')
    previous = registry.goal_departure(**query)
    expect(previous).to include(reason: 'unregistered', generation: 7)
    expect(announce).to eq(0)
    expect(announce(generation: 6)).to eq(0)
    expect(registry.goal_departure(**query)).to eq(previous)
    at_second(seconds: 1)
    expect(announce(generation: 1, registered_at: Time.now.utc.iso8601(9))).to eq(1)
    expect(announce(generation: 15)).to eq(0)
    expect(registry.goal_departure(**query)).to be_nil
    expect(registry.goal_capability(**query)).to eq(available: true, generation: 1)
    client.unregister(agent_id: 'reviewer')
    expect(sent.map { |item| item[:transition_id] }.uniq.size).to eq(2)
    expect(registry.goal_departure(**query)).to include(generation: 1)
    at_second(seconds: 2)
    expect(announce(generation: 2, registered_at: (start + 1).iso8601(9))).to eq(1)
    expect(registry.goal_departure(**query)).to be_nil
  end

  it 'preserves the registration timestamp over relays and identifies a lifetime consistently at each observer' do
    at_second(seconds: 0.25)
    expect(announce(registered_at: (start + 0.125).iso8601(9))).to eq(1)
    expect(client.heartbeat(agent_id: 'reviewer')).to eq(success: false, error: :not_registered)
    snapshot = nil
    allow(client).to receive(:publish_gossip_message) { |peers| snapshot = peers.fetch(0) }
    client.publish_gossip
    expect(snapshot).to include(generation: 7, registered_at: (start + 0.125).iso8601(9))
    other = Legion::Extensions::Mesh::Client.new
    expect(other.merge_gossip(incoming_peers: [snapshot], sender: 'relay')).to include(merged: 1)
    client.unregister(agent_id: 'reviewer')
    at_second(seconds: 9)
    observed = []
    other.send(:mesh_registry).expire_peers { |notice| observed << notice }
    expect(observed).to contain_exactly(hash_including(transition_id: sent.first[:transition_id], reason: 'expired'))
    expect(client.dispatch_gossip_message(**sent.first)).to include(success: false)
    expect(registry.goal_departure(**query)).to be_nil
  end

  it 'allows a newer registration to restart its counter before expiry, including within the same second' do
    expect(announce).to eq(1)
    at_second(seconds: 0.5)
    expect(announce(generation: 1, registered_at: Time.now.utc.iso8601(9))).to eq(1)
    expect(announce(generation: 9)).to eq(0)
    expect(announce(generation: 1, registered_at: nil)).to eq(0)
    expect(announce(generation: 2, registered_at: nil)).to eq(1)
    expect(registry.goal_capability(**query)).to eq(available: true, generation: 2)
    expect(sent).to be_empty
  end

  it 'rechecks each expiry if a peer rejoins during publication of another notice' do
    announce(agent_id: 'other')
    announce
    at_second(seconds: 9)
    notices = []
    registry.expire_peers do |notice|
      notices << notice[:agent_id]
      expect(announce(generation: 8)).to eq(1)
    end
    expect(notices).to eq(['other'])
    expect(registry.goal_departure(**query)).to be_nil
    expect(registry.goal_capability(**query)).to eq(available: true, generation: 8)
  end

  it 'keeps the local transition on a disconnected observer without retrying when transport recovers' do
    announce
    allow(client).to receive(:transport_connected?).and_return(false)
    client.unregister(agent_id: 'reviewer')
    allow(client).to receive(:transport_connected?).and_return(true)
    client.publish_gossip
    expect(sent).to be_empty
    expect(registry.goal_departure(**query)).to include(reason: 'unregistered')
    expect(registry.messages).to be_empty
  end

  it 'requires the exact configured requester, capability, observer and remote membership' do
    registry.register_agent('reviewer', node: 'peer', capabilities: [:comparison])
    registry.unregister_agent('reviewer')
    expect(registry.goal_departure(**query)).to be_nil
    at_second(seconds: 1)
    announce(generation: 8)
    client.unregister(agent_id: 'reviewer')
    expect(registry.goal_departure(**query)).to include(agent_id: 'reviewer')
    expect(registry.goal_departure(**query, requester: 'other')).to be_nil
    expect(registry.goal_departure(**query, capability: 'other')).to be_nil
    # Request overlays union arrays. Simulate replacement of the operator's rules.
    original = registry.settings
    [{ enabled: false }, { client_name: 'different' }, { goal_providers: [] }, { goal_providers: [rule.merge(node: 'other')] }].each do |override|
      allow(registry).to receive(:settings).and_return(original.merge(override))
      expect(registry.goal_departure(**query, goal_providers: [rule])).to be_nil
    end
  end

  it 'suppresses warnings for a live alternative and for ambiguous losses' do
    other = rule.merge(agent_id: 'alternative')
    Legion::Settings.with_overlay(extensions: { mesh: { goal_providers: [rule, other] } }) do
      announce
      announce(agent_id: 'alternative')
      client.unregister(agent_id: 'reviewer')
      expect(registry.goal_departure(**query)).to be_nil
      expect(registry.goal_capability(**query)).to include(available: true)
      client.unregister(agent_id: 'alternative')
      expect(registry.goal_departure(**query)).to be_nil
    end
  end

  it 'does not transfer a peer observation to a different client during expiry' do
    announce
    Legion::Settings.with_overlay(extensions: { mesh: { client_name: 'different' } }) do
      at_second(seconds: 9)
      client.publish_gossip
      expect(registry.goal_departure(**query)).to be_nil
    end
  end

  it 'records just one transition if explicit unregistration races with expiry' do
    announce
    at_second(seconds: 9)
    publications = Queue.new
    ready = Queue.new
    start_gate = Queue.new
    operations = [->(&block) { registry.unregister_agent('reviewer', &block) }, ->(&block) { registry.expire_peers(&block) }]
    threads = operations.map do |operation|
      Thread.new do
        Legion::Settings.with_overlay(extensions: { mesh: policy }) do
          ready << true
          start_gate.pop
          operation.call { |notice| publications << notice }
        end
      end
    end
    threads.size.times { ready.pop }
    threads.size.times { start_gate << true }
    threads.each(&:value)
    expect(publications.size).to eq(1)
    expect(registry.goal_departure(**query)).to include(transition_id: publications.pop[:transition_id])
    expect(registry.count).to be_zero
  end

  it 'keeps unknown or already stale advertisements out of the planning signal' do
    announce(last_seen: (start - 60).iso8601(9), registered_at: nil)
    at_second(seconds: 9)
    client.publish_gossip
    expect(registry.goal_departure(**query)).to be_nil
    expect(sent).to be_empty
  end

  it 'bounds retained departures and does not revive a record by increasing its TTL' do
    announce
    client.unregister(agent_id: 'reviewer')
    2.times do |index|
      agent_id = "worker-#{index}"
      announce(agent_id: agent_id)
      client.unregister(agent_id: agent_id)
    end
    expect(registry.goal_departure(**query)).to be_nil
    at_second(seconds: 1)
    announce(generation: 9)
    client.unregister(agent_id: 'reviewer')
    at_second(seconds: 10)
    Legion::Settings.with_overlay(extensions: { mesh: { gossip: { peer_ttl: 120 } } }) do
      expect(registry.goal_departure(**query)).to be_nil
    end
  end

  it 'distinguishes a repeated generation from a new registration with the same counter' do
    announce
    client.unregister(agent_id: 'reviewer')
    at_second(seconds: 0.25)
    expect(announce).to eq(0)
    expect(registry.goal_departure(**query)).to include(generation: 7)
    expect(announce(registered_at: Time.now.utc.iso8601(9))).to eq(1)
    expect(registry.goal_departure(**query)).to be_nil
    client.unregister(agent_id: 'reviewer')
    expect(sent.map { |item| item[:generation] }).to eq([7, 7])
    expect(sent.map { |item| item[:transition_id] }.uniq.size).to eq(2)
  end

  it 'clears retained records on an idle gossip pass without a query or another departure' do
    announce
    client.unregister(agent_id: 'reviewer')
    records = registry.instance_variable_get(:@departures)
    at_second(seconds: 7)
    client.publish_gossip
    expect(records).to have_key('reviewer')
    at_second(seconds: 8)
    client.publish_gossip
    expect(records).to be_empty
    expect(sent.size).to eq(1)
    expect(announce(generation: 1, registered_at: Time.now.utc.iso8601(9))).to eq(1)
    expect(registry.goal_capability(**query)).to eq(available: true, generation: 1)
  end

  it 'continues a local counter during retention but starts a new lifetime after expiry without a gossip tick' do
    registry.register_agent('worker')
    registry.unregister_agent('worker')
    at_second(seconds: 1)
    registry.register_agent('worker')
    expect(registry.agents.fetch('worker')[:generation]).to eq(2)
    registry.unregister_agent('worker')
    at_second(seconds: 9)
    registry.register_agent('worker')
    expect(registry.agents.fetch('worker')[:generation]).to eq(1)
  end
end
