# frozen_string_literal: true

require 'legion/extensions/mesh/transport/gaia_frame'
require 'legion/transport/exchanges/agent'

module Legion
  module Extensions
    module Mesh
      module Transport
        module Messages
          class GaiaInboundReceive < Legion::Transport::Message
            include Legion::Extensions::Mesh::Transport::GaiaFrame

            def exchange(**)
              Legion::Transport::Exchanges::Agent
            end

            def routing_key(**)
              "agent.#{message.fetch(:worker_id)}"
            end

            def type(**)
              'input_frame'
            end
          end
        end
      end
    end
  end
end
