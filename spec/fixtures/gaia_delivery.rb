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
