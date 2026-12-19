# frozen_string_literal: true

require 'legion/extensions/transport'
require 'legion/extensions/mesh/helpers/gaia_router'

module Legion
  module Extensions
    module Mesh
      module Transport
        extend Legion::Extensions::Transport
        extend Legion::Settings::Helper

        # Adding the gaia exchange disables the builder's single-exchange default.
        # Preserve the two existing Mesh bindings, excluding private frame queues.
        def self.e_to_q(**)
          %w[gossip preference].map do |name|
            { from: Legion::Extensions::Mesh::Transport::Exchanges::Fanout, to: name,
              routing_key: "#{amqp_prefix}.runners.#{name}.#" }
          end
        end

        def self.additional_e_to_q(**)
          return [] unless transport_connected?

          bindings = []
          agent = Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: :agent)
          router = Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: :router)
          # Exclusive broker queues must be declared on their receiving
          # connection, never on the host's temporary topology connection.
          if transport_lite_mode? && agent && Legion::Extensions::Mesh::Helpers::GaiaRouter.enabled?(config: settings, actor: :gaia_inbound)
            bindings << { from: Legion::Transport::Exchanges::Agent, to: Legion::Extensions::Mesh::Transport::Queues::GaiaInbound,
                          routing_key: "agent.#{agent.worker_id}" }
          end
          if router && (transport_lite_mode? || router.broker_configured?) &&
             Legion::Extensions::Mesh::Helpers::GaiaRouter.enabled?(config: settings, actor: :gaia_outbound)
            bindings << { from: Legion::Extensions::Mesh::Transport::Exchanges::Gaia, to: Legion::Extensions::Mesh::Transport::Queues::GaiaOutbound,
                          routing_key: 'gaia.outbound' }
          end
          bindings
        end
      end
    end
  end
end
