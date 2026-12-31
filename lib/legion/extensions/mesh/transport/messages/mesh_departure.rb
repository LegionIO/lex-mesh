# frozen_string_literal: true

module Legion
  module Extensions
    module Mesh
      module Transport
        module Messages
          class MeshDeparture < Legion::Transport::Message
            def exchange
              Legion::Extensions::Mesh::Transport::Exchanges::Fanout
            end

            def routing_key
              'mesh.departure'
            end

            def message
              {
                type:         'mesh_departure',
                agent_id:     @options[:agent_id],
                capabilities: @options[:capabilities] || [],
                departed_at:  @options.fetch(:departed_at) { Time.now.to_s }
              }.merge(@options.slice(:version, :transition_id, :node, :generation, :reason))
            end

            def type
              'mesh_departure'
            end
          end
        end
      end
    end
  end
end
