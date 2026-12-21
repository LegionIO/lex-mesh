# frozen_string_literal: true

require 'legion/extensions/mesh/transport/peer_subscription'

module Legion
  module Extensions
    module Mesh
      module Actor
        class PreferenceListener < Legion::Extensions::Actors::Subscription
          include Legion::Extensions::Mesh::Transport::PeerSubscription

          def runner_class
            Legion::Extensions::Mesh::Runners::Preferences
          end

          def runner_function
            'dispatch_preference_message'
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
            Legion::Extensions::Mesh::Transport::Queues::Preference
          end

          def enabled? # rubocop:disable Legion/Extension/ActorEnabledSideEffects
            name = settings[:client_name]
            super && transport_connected? && name.is_a?(String) && !name.strip.empty?
          end

          # This exclusive queue must bind on the live receiving connection.
          def prepare(**)
            super()
            return unless @queue && enabled? && (transport_lite_mode? || @consumer)

            exchange = Legion::Transport::Exchanges::Agent.new(channel: @queue.channel, tenant_id: @queue.tenant_id)
            @queue.bind(exchange, routing_key: @queue.bind_routing_key)
          end
        end
      end
    end
  end
end
