# frozen_string_literal: true

require 'legion/extensions/mesh/transport/peer_subscription'
require 'legion/extensions/mesh/helpers/pending_requests'

module Legion
  module Extensions
    module Mesh
      module Actor
        class PreferenceListener < Legion::Extensions::Actors::Subscription
          include Legion::Extensions::Mesh::Transport::PeerSubscription

          def initialize(**)
            @listener_token = Object.new.freeze
            super
          end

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
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            super()
            unless @queue && enabled? && (transport_lite_mode? || @consumer)
              log.debug 'action=prepare_preference_listener status=skipped reason=not_ready'
              return
            end

            exchange = Legion::Transport::Exchanges::Agent.new(channel: @queue.channel, tenant_id: @queue.tenant_id)
            result = @queue.bind(exchange, routing_key: @queue.bind_routing_key)
            Legion::Extensions::Mesh::Helpers::PendingRequests.hosted(client_name: settings[:client_name], listener: @listener_token)
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.info "action=prepare_preference_listener status=bound elapsed_ms=#{elapsed_ms}"
            result
          end

          def cancel(**)
            Legion::Extensions::Mesh::Helpers::PendingRequests.detach!(listener: @listener_token)
            log.debug 'action=cancel_preference_listener status=detached'
            super
          end
        end
      end
    end
  end
end
