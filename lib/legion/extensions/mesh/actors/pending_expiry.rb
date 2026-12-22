# frozen_string_literal: true

require 'legion/extensions/mesh/helpers/validation'

module Legion
  module Extensions
    module Mesh
      module Actor
        class PendingExpiry < Legion::Extensions::Actors::Every
          def runner_class
            Legion::Extensions::Mesh::Runners::Preferences
          end

          def runner_function
            'expire_pending_requests'
          end

          def time(**)
            seconds = settings[:intervals][:pending_expiry]
            log.debug { "action=schedule_pending_expiry interval_seconds=#{seconds}" }
            Legion::Extensions::Mesh::Helpers::Validation.validate_duration!(value: seconds, key: :pending_expiry)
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
