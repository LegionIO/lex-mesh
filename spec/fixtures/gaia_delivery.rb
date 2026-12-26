# frozen_string_literal: true

# Optional integration check for a host bundle that includes this Mesh version.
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

require_relative 'gaia_delivery_cases'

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

MeshDeliveryCases.run { activate_frame_subscriptions }

# The host drains the entire pool, including workers without a consumer.
# Only one worker can claim a role. The opposite role has no attachment.
def check_single_role_shutdown(role:, **)
  router = Legion::Extensions::Mesh::Helpers::GaiaRouter
  session = router.attach(role: role, receiver: MeshFixtureReceiver.new, worker_id: 'worker-a', allowed_worker_ids: ['worker-a'])
  actors = activate_frame_subscriptions
  raise 'expected exactly one active listener' unless actors == [router.listener(role: role)]

  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
  raise "undrained #{role} pool" if Legion::Extensions.shutdown(deadline: deadline) == :quiescing
  raise 'frame listener survived shutdown' if router.listener(role: role)
ensure
  session&.close!
end

if Legion::Extensions::Actors::Subscription.method_defined?(:wait_for_callbacks)
  begin
    Legion::Transport::Connection.setup
    Legion::Settings[:extensions][:mesh].merge!(workers: 3, runners: {})
    %i[agent router].each { |role| check_single_role_shutdown(role: role) }
  ensure
    Legion::Transport::Connection.shutdown
  end
end
