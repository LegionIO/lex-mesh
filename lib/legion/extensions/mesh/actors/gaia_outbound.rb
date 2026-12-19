# frozen_string_literal: true

require 'legion/extensions/actors/subscription'
require 'legion/extensions/mesh/transport/gaia_subscription'

module Legion
  module Extensions
    module Mesh
      module Actor
        class GaiaOutbound < Legion::Extensions::Actors::Subscription
          include Legion::Extensions::Mesh::Transport::GaiaSubscription

          # This is a private handoff, with no task row, status or downstream chain.
          use_runner false
          generate_task false
          check_subtask false
          prefetch 1

          def runner_function(**)
            :receive
          end

          private

          def role
            :router
          end
        end
      end
    end
  end
end
