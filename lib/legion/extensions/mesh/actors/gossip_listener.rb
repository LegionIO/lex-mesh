# frozen_string_literal: true

require 'legion/extensions/mesh/transport/peer_subscription'

module Legion
  module Extensions
    module Mesh
      module Actor
        class GossipListener < Legion::Extensions::Actors::Subscription
          include Legion::Extensions::Mesh::Transport::PeerSubscription

          def runner_class
            Legion::Extensions::Mesh::Runners::Mesh
          end

          def runner_function
            'dispatch_gossip_message'
          end

          def check_subtask?
            false
          end

          def generate_task?
            false
          end

          def use_runner?
            false
          end

          def queue
            Legion::Extensions::Mesh::Transport::Queues::Gossip
          end

          def enabled? # rubocop:disable Legion/Extension/ActorEnabledSideEffects
            super && transport_connected?
          end
        end
      end
    end
  end
end
