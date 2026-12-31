# frozen_string_literal: true

require 'legion/extensions/mesh/helpers/validation'

module Legion
  module Extensions
    module Mesh
      module Actor
        class Gossip < Legion::Extensions::Actors::Every
          def runner_class
            Legion::Extensions::Mesh::Runners::Mesh
          end

          def function
            :publish_gossip
          end

          def time(**)
            seconds = settings[:intervals][:gossip]
            log.debug { "action=schedule_gossip interval_seconds=#{seconds}" }
            Legion::Extensions::Mesh::Helpers::Validation.validate_duration!(value: seconds, key: :gossip)
            seconds
          end

          def use_runner?
            true
          end

          def check_subtask?
            false
          end

          def generate_task?
            false
          end

          def args
            {}
          end
        end
      end
    end
  end
end
