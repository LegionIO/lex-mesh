# frozen_string_literal: true

require 'legion/extensions/mesh/transport/gaia_frame'
require 'legion/extensions/mesh/transport/exchanges/gaia'

module Legion
  module Extensions
    module Mesh
      module Transport
        module Messages
          class GaiaOutboundReceive < Legion::Transport::Message
            include Legion::Extensions::Mesh::Transport::GaiaFrame

            def exchange(**)
              Legion::Extensions::Mesh::Transport::Exchanges::Gaia
            end

            def routing_key(**)
              'gaia.outbound'
            end

            def type(**)
              'output_frame'
            end
          end
        end
      end
    end
  end
end
