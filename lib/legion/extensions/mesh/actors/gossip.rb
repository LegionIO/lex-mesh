# frozen_string_literal: true

require 'legion/extensions/mesh/helpers/policy'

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
            Legion::Extensions::Mesh::Helpers::Policy.interval(actor: :gossip)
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
