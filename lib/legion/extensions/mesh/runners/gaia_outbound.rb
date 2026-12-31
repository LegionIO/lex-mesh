# frozen_string_literal: true

require 'legion/extensions/mesh/helpers/gaia_router'
require 'legion/extensions/mesh/helpers/gaia_router/internal'

module Legion
  module Extensions
    module Mesh
      module Runners
        module GaiaOutbound
          include Legion::Extensions::Helpers::Lex
          extend Legion::Extensions::Definitions
          extend Legion::Extensions::Mesh::Helpers::GaiaRouter::Internal

          definition :receive,
                     desc: 'Hand a verified reply to the active channel router.',
                     remote_invocable: false, mcp_exposed: false,
                     inputs: {
                       payload:  { type: :hash, required: true },
                       delivery: { type: :object, required: false, desc: 'In-process subscription capability' }
                     },
                     outputs: { success: { type: :boolean }, reason: { type: :symbol } }

          def receive(payload:, delivery: nil, **)
            log.debug { "action=gaia_outbound role=router delivery_present=#{!delivery.nil?}" }
            Legion::Extensions::Mesh::Helpers::GaiaRouter.receive(role: :router, delivery: delivery, payload: payload)
          end
        end
      end
    end
  end
end
