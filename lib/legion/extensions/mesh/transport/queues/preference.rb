# frozen_string_literal: true

require 'legion/transport'
require 'legion/extensions/mesh/settings'

module Legion
  module Extensions
    module Mesh
      module Transport
        module Queues
          class Preference < Legion::Transport::Queues::Agent
            include Legion::Settings::Helper

            def initialize(agent_id: settings[:client_name], **)
              raise ArgumentError, 'missing Mesh client identity' unless agent_id.is_a?(String) && !agent_id.strip.empty?

              super
            end

            def queue_name(**)
              "agent.#{@agent_id}.preferences"
            end

            alias bind_routing_key queue_name
          end
        end
      end
    end
  end
end
