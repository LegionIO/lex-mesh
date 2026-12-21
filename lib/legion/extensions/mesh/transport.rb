# frozen_string_literal: true

require 'legion/extensions/transport'
require 'legion/extensions/mesh/helpers/gaia_router'

module Legion
  module Extensions
    module Mesh
      module Transport
        extend Legion::Extensions::Transport

        # Exclusive preference queues bind on their receiving connection.
        # Only gossip belongs on the Mesh fanout exchange.
        def self.e_to_q(**)
          [{ from: Legion::Extensions::Mesh::Transport::Exchanges::Fanout, to: 'gossip', routing_key: 'mesh.gossip' }]
        end

        def self.additional_e_to_q(**)
          return [] unless transport_connected?

          bindings = []
          agent = Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: :agent)
          router = Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: :router)
          # Exclusive broker queues must be declared on their receiving
          # connection, never on the host's temporary topology connection.
          if transport_lite_mode? && agent && Legion::Extensions::Mesh::Helpers::GaiaRouter.enabled?(actor: :gaia_inbound)
            bindings << { from: Legion::Transport::Exchanges::Agent, to: Legion::Extensions::Mesh::Transport::Queues::GaiaInbound,
                          routing_key: "agent.#{agent.worker_id}" }
          end
          if router && (transport_lite_mode? || router.broker_configured?) &&
             Legion::Extensions::Mesh::Helpers::GaiaRouter.enabled?(actor: :gaia_outbound)
            bindings << { from: Legion::Extensions::Mesh::Transport::Exchanges::Gaia, to: Legion::Extensions::Mesh::Transport::Queues::GaiaOutbound,
                          routing_key: 'gaia.outbound' }
          end
          bindings
        end
      end
    end
  end
end
