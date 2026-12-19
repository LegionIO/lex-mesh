# frozen_string_literal: true

require 'legion/extensions/mesh/helpers/policy'

module Legion
  module Extensions
    module Mesh
      module Actor
        class SilenceWatchdog < Legion::Extensions::Actors::Every
          def runner_class
            Legion::Extensions::Mesh::Runners::Mesh
          end

          def runner_function
            'expire_silent_agents'
          end

          def time(**)
            Legion::Extensions::Mesh::Helpers::Policy.interval(actor: :silence_watchdog)
          end

          def use_runner?
            false
          end

          def check_subtask?
            false
          end

          def generate_task?
            false
          end
        end
      end
    end
  end
end
