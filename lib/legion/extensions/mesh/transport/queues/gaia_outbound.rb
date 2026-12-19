# frozen_string_literal: true

require 'legion/extensions/mesh/helpers/gaia_router'

module Legion
  module Extensions
    module Mesh
      module Transport
        module Queues
          class GaiaOutbound < Legion::Transport::Queue
            def initialize(**)
              listener = Legion::Extensions::Mesh::Helpers::GaiaRouter.listener(role: :router)
              super(channel: listener&.subscription_channel)
            end

            def queue_name(**)
              'gaia.outbound'
            end

            # Preserve the declaration of existing durable outbound queues.
            def dlx_exchange_name(**)
              'outbound.dlx'
            end
          end
        end
      end
    end
  end
end
