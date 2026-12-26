# frozen_string_literal: true

# Run in the host bundle with Lite transport only. Exercise the real actor
# loader, identity synchronization, queue, metadata decoder and callback.
require 'legion/logging'
require 'legion/settings'
require 'legion/transport'
require 'legion/cache/helper'
require 'legion/crypt/helper'
require 'legion/data/helper'
require 'legion/json/helper'
require 'legion/extensions'
require 'legion/identity/resolver'
require 'legion/extensions/mesh'

raise 'expected Lite' unless Legion::Transport::Connection.lite_mode?

begin
  Legion::Transport::Connection.setup
  Legion::Settings.loader.settings[:data] = { connected: false }
  Legion::Settings.loader.settings[:api] = { lex_routes: { enabled: true } }
  Legion::Settings[:client][:name] = 'host-agent'
  Legion::Settings[:extensions][:mesh].merge!(client_name: 'stale-agent', capabilities: ['search'])
  Legion::Settings[:transport][:messages][:encrypt] = false
  Legion::Identity::Resolver.sync_mesh_client!
  Legion::Extensions::Mesh.autobuild

  heartbeat = Legion::Extensions::Mesh::Actor::Heartbeat.allocate
  raise 'wrong heartbeat name' unless heartbeat.args == { agent_id: 'host-agent' }
  raise 'heartbeat failed' unless heartbeat.manual == { alive: true }
  raise 'not registered' unless Legion::Extensions::Mesh::Runners::Mesh.find_agents(capability: :search)[:agents] == ['host-agent']

  gossip = Legion::Extensions::Mesh::Actor::GossipListener.new
  gossip.prepare
  gossip.activate
  peers = [
    { agent_id: 'host-agent', node: 'host-agent', generation: 1, capabilities: ['other'] },
    { agent_id: 'remote-agent', node: 'relay', generation: 1, status: :online, last_seen: Time.now.utc.to_s, capabilities: ['review'] }
  ]
  Legion::Extensions::Mesh::Transport::Messages::Gossip.new(sender: 'relay', peers: peers).publish
  raise 'remote peer missing' unless Legion::Extensions::Mesh::Runners::Mesh.find_agents(capability: :review)[:agents] == ['remote-agent']
  raise 'relay replaced local registration' unless Legion::Extensions::Mesh::Runners::Mesh.find_agents(capability: :other)[:agents].empty?

  listener = Legion::Extensions::Mesh::Actor::PreferenceListener.new
  listener.prepare
  listener.activate
  queue = listener.instance_variable_get(:@queue)
  raise 'wrong queue' unless queue.name == 'agent.host-agent.preferences' && queue.bind_routing_key == queue.name

  received = []
  query = Legion::Extensions::Mesh::Runners::Preferences.query_preferences(target_agent_id: 'host-agent', callback: ->(reply) { received << reply })
  raise 'preference query failed' unless query[:source] == :pending
  raise 'preference response missing' unless received == [Legion::Extensions::Mesh.default_settings[:preferences][:defaults]]

  rejected = Legion::Extensions::Mesh::Runners::Preferences.query_preferences(target_agent_id: 'unroutable')
  raise 'unroutable query left pending' unless rejected[:source] == :local_default && rejected[:error] == :query_failed
ensure
  begin
    receivers = [listener, gossip].compact
    receivers.each(&:cancel)
    if Legion::Extensions::Actors::Subscription.method_defined?(:wait_for_callbacks)
      receivers.each do |actor|
        raise 'Mesh callbacks did not drain' unless actor.wait_for_callbacks(deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC))
      end
    end
  ensure
    Legion::Transport::Connection.shutdown
  end
end
