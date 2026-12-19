# frozen_string_literal: true

require 'bundler/setup'
require_relative 'mesh_host'
require_relative 'gaia_delivery_cases'

require 'legion/extensions/mesh'
require 'legion/extensions/mesh/runners/gaia_inbound'
require 'legion/extensions/mesh/runners/gaia_outbound'
require 'legion/extensions/mesh/actors/gaia_inbound'
require 'legion/extensions/mesh/actors/gaia_outbound'
require 'legion/extensions/mesh/transport/queues/gaia_inbound'
require 'legion/extensions/mesh/transport/queues/gaia_outbound'

MeshDeliveryCases.run do
  # Let Mesh claim its own consumers when several workers start together.
  workers = Legion::Settings[:extensions][:mesh][:workers]
  instances = [Legion::Extensions::Mesh::Actor::GaiaInbound, Legion::Extensions::Mesh::Actor::GaiaOutbound].flat_map do |actor_class|
    raise 'not a literal subscription' unless actor_class.superclass == Legion::Extensions::Actors::Subscription

    Array.new(workers) { actor_class.new }
  end
  instances.each(&:prepare)
  instances.each(&:activate)
  instances.select { |instance| instance.instance_variable_get(:@consumer) }
end
