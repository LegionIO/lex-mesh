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

            RECEIPT_KIND = 'teams_delivery_v1'

            def exchange(**)
              Legion::Transport::Exchanges::Agent
            end

            def routing_key(**)
              "agent.#{message.fetch(:worker_id)}"
            end

            def type(**)
              @options.fetch(:frame)[:kind] == RECEIPT_KIND ? RECEIPT_KIND : 'input_frame'
            end
          end
        end
      end
    end
  end
end
