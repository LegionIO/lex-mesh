# frozen_string_literal: true

require 'legion/extensions/mesh/helpers/validation'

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
            seconds = settings[:intervals][:silence_watchdog]
            log.debug { "action=schedule_silence_watchdog interval_seconds=#{seconds}" }
            Legion::Extensions::Mesh::Helpers::Validation.validate_duration!(value: seconds, key: :silence_watchdog)
            seconds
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
