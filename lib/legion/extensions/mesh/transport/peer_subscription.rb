# frozen_string_literal: true

module Legion
  module Extensions
    module Mesh
      module Transport
        # Pooled actors are constructed before startup predicates are checked.
        # Lite queues use the host's subscribe callback without a Bunny consumer.
        module PeerSubscription
          def initialize(**)
            active = enabled?
            log.debug { "action=peer_subscription enabled=#{active}" }
            super if active
          end

          def prepare(**)
            return unless @queue && enabled?
            return super() unless transport_lite_mode?
            return if @dedicated_channel&.open?

            @dedicated_channel = create_dedicated_channel
            @queue = queue.new(channel: @dedicated_channel)
            @dedicated_channel.prefetch(prefetch)
          end

          def activate(**)
            return unless @queue && enabled?

            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            result = if transport_lite_mode?
                       subscribe if @dedicated_channel&.open? && !@consumer
                     else
                       super()
                     end
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.info "action=activate_peer_subscription consumer=#{!@consumer.nil?} elapsed_ms=#{elapsed_ms}"
            result
          end

          def cancel(**)
            # LegionIO 1.9.61 introduced callback-aware cancellation. Retire the
            # legacy Lite branch when that is the minimum supported host.
            return super() if Legion::Extensions::Actors::Subscription.method_defined?(:wait_for_callbacks)
            return true unless @queue
            return super() unless transport_lite_mode?

            @consumer&.cancel
            @dedicated_channel.close if @dedicated_channel&.open?
            true
          end
        end
      end
    end
  end
end
