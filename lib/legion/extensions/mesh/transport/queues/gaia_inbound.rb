# frozen_string_literal: true

require 'legion/extensions/mesh/helpers/gaia_router'
require 'legion/transport/queues/agent'

module Legion
  module Extensions
    module Mesh
      module Transport
        module Queues
          class GaiaInbound < Legion::Transport::Queues::Agent
            def initialize(**)
              agent = Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: :agent)
              raise IOError, 'no active GAIA worker' unless agent

              listener = Legion::Extensions::Mesh::Helpers::GaiaRouter.listener(role: :agent)
              super(agent_id: agent.worker_id, channel: listener&.subscription_channel)
            end
          end
        end
      end
    end
  end
end
