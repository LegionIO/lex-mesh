# frozen_string_literal: true

module Legion
  module Extensions
    module Mesh
      module Transport
        # Pooled actors are constructed before startup predicates are checked.
        # Lite queues use the host's subscribe callback without a Bunny consumer.
        module PeerSubscription
          def initialize(**)
            super if enabled?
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
            return super() unless transport_lite_mode?

            subscribe if @dedicated_channel&.open? && !@consumer
          end

          def cancel(**)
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
