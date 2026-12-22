# frozen_string_literal: true

require 'legion/transport'

module Legion
  module Extensions
    module Mesh
      module Transport
        # A durable quorum reply queue can have several consumers. Its reply
        # tokens belong to only one router. This private, unbound ownership
        # queue is declared on the receiving connection during prepare only.
        class GaiaRouterOwner < Legion::Transport::Queue
          def queue_name(**)
            'gaia.outbound.owner'
          end

          def queue_options(**)
            { durable: false, exclusive: true, auto_delete: true, arguments: { 'x-queue-type': 'classic' } }
          end

          def dlx_enabled(**)
            false
          end
        end
      end
    end
  end
end
