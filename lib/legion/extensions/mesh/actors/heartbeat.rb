# frozen_string_literal: true

require 'legion/extensions/mesh/helpers/validation'

module Legion
  module Extensions
    module Mesh
      module Actor
        class Heartbeat < Legion::Extensions::Actors::Every
          def runner_class
            Legion::Extensions::Mesh::Runners::Mesh
          end

          def runner_function
            'heartbeat'
          end

          def time(**)
            seconds = settings[:intervals][:heartbeat]
            log.debug { "action=schedule_heartbeat interval_seconds=#{seconds}" }
            Legion::Extensions::Mesh::Helpers::Validation.validate_duration!(value: seconds, key: :heartbeat)
            seconds
          end

          def run_now?
            true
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

          def args
            { agent_id: settings[:client_name] }
          end
        end
      end
    end
  end
end
