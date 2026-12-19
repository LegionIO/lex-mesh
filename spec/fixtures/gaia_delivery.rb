# frozen_string_literal: true

# Exercise the actual host builders, preparation pool and cancellation logic in
# a fresh process. The parent suite also tests the normal broker code path.
require 'legion/logging'
require 'legion/settings'
require 'legion/transport'
require 'legion/cache/helper'
require 'legion/crypt/helper'
require 'legion/data/helper'
require 'legion/json/helper'
require 'legion/extensions'
require 'legion/extensions/mesh'
require 'legion/extensions/mesh/helpers/gaia_router'

raise 'only the in-process transport is permitted here' unless Legion::Transport::Connection.lite_mode?

class MeshFixtureReceiver
  attr_reader :inputs, :outputs

  def initialize(**)
    @inputs = []
    @outputs = []
  end

  def ingest_from_payload(payload:, session:, **)
    @inputs << [payload, session]
    { ingested: true }
  end

  def route_outbound(payload:, session:, **)
    @outputs << [payload, session]
    { delivered: true }
  end
end

def activate_frame_subscriptions(**)
  Legion::Extensions::Mesh.autobuild
  subscription_entries = Legion::Extensions::Mesh.actors.values_at(:gaia_inbound, :gaia_outbound)
  raise 'missing literal subscriptions' unless subscription_entries.all? { |entry| entry[:type] == 'literal' }
  raise 'private route exposed' if Legion::Extensions::Mesh.routes.keys.any? { |route| route.include?('gaia_') }

  instances = Concurrent::Array.new
  Legion::Extensions.instance_variable_set(:@running_instances, instances)
  Legion::Extensions.instance_variable_set(:@local_tasks, Concurrent::Array.new)
  Legion::Extensions.instance_variable_set(:@subscription_tasks, Concurrent::Array.new)
  Legion::Extensions.send(:hook_subscription_actors_pooled, subscription_entries)
  instances.select { |instance| instance.instance_variable_get(:@consumer) }
end

def cancel_frame_subscriptions(actors:, **)
  actors.each do |actor|
    consumer = actor.instance_variable_get(:@consumer)
    channel = actor.instance_variable_get(:@queue).channel
    actor.cancel
    actor.cancel
    raise 'consumer leaked' unless consumer.cancelled?
    raise 'channel leaked' if channel.open?
  end
end

Legion::Transport::Connection.setup
Legion::Settings.loader.settings[:data] = { connected: false }
Legion::Settings.loader.settings[:api] = { lex_routes: { enabled: true } }
Legion::Settings[:client][:name] = 'test-agent'
Legion::Settings[:extensions][:mesh] = { workers: 3 }

receiver = MeshFixtureReceiver.new
raise 'unexpected default subscription' unless activate_frame_subscriptions.empty?

agent = Legion::Extensions::Mesh::Helpers::GaiaRouter.attach(role: :agent, receiver: receiver, worker_id: 'worker-a')
worker_only = activate_frame_subscriptions
raise 'wrong worker role' unless worker_only.map(&:class) == [Legion::Extensions::Mesh::Actor::GaiaInbound]

cancel_frame_subscriptions(actors: worker_only)
replacement = Legion::Extensions::Mesh::Actor::GaiaInbound.new
replacement.prepare
retired = replacement.subscription_channel
retired.close
replacement.activate
raise 'closed channel was reused' if replacement.subscription_channel.equal?(retired)
raise 'replacement was not activated' unless replacement.ready?

cancel_frame_subscriptions(actors: [replacement])
router = Legion::Extensions::Mesh::Helpers::GaiaRouter.attach(role: :router, receiver: receiver, allowed_worker_ids: ['worker-a'])
actors = activate_frame_subscriptions
raise 'duplicate or missing consumer' unless actors.size == 2

actors.each do |actor|
  raise 'task pipeline enabled' if actor.use_runner? || actor.check_subtask? || actor.generate_task?
  raise 'selector influenced by message' unless actor.find_function(function: 'stop') == :receive

  actor.prepare
  actor.activate
end

input = { id: 'message-1', worker_id: 'worker-a', route_token: '0' * 64, channel_id: :cli, principal_id: 'user-1',
          received_at: '2026-12-18T17:00:00Z', routed_at: '2026-12-18T17:00:04Z', content: 'sample' }
output = { id: 'output-1', worker_id: 'worker-a', route_token: '0' * 64, channel_id: :cli, in_reply_to: 'message-1',
           metadata: { identity: 'user-1' }, content: 'reply' }

# A structurally valid raw publication, even on the correct route, carries no
# local delivery capability. A replay after the real handoff is also refused.
Legion::Extensions::Mesh::Transport::Messages::GaiaInboundReceive.new(frame: input).publish
raise 'untrusted local input' unless receiver.inputs.empty?
raise 'publish rejected' unless router.publish_input(frame: input, worker_id: 'worker-a')[:success]
raise 'reply rejected' unless agent.publish_output(frame: output)[:success]

Legion::Extensions::Mesh::Transport::Messages::GaiaOutboundReceive.new(frame: output).publish
raise 'wrong input' unless receiver.inputs == [[Legion::JSON.load(Legion::JSON.dump(input)), agent]]
raise 'wrong output' unless receiver.outputs == [[Legion::JSON.load(Legion::JSON.dump(output)), router]]

agent.close!
raise 'stale attachment' if router.publish_input(frame: input, worker_id: 'worker-a')[:success]

cancel_frame_subscriptions(actors: actors)
router_only = activate_frame_subscriptions
raise 'wrong router role' unless router_only.map(&:class) == [Legion::Extensions::Mesh::Actor::GaiaOutbound]

cancel_frame_subscriptions(actors: router_only)
router.close!
Legion::Settings[:extensions][:mesh][:runners] = { gaia_inbound: { enabled: false } }
agent = Legion::Extensions::Mesh::Helpers::GaiaRouter.attach(role: :agent, receiver: receiver, worker_id: 'worker-a')
raise 'disabled actor started' unless activate_frame_subscriptions.empty?

agent.close!
Legion::Transport::Connection.shutdown
