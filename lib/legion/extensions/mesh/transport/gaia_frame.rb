# frozen_string_literal: true

require 'legion/transport'

module Legion
  module Extensions
    module Mesh
      module Transport
        # The established GAIA protocol has a flat frame body. Delivery options
        # are owned here, never copied from the caller or a previous envelope.
        module GaiaFrame
          include Legion::Transport::Helper

          def initialize(frame:, signed_frame: nil, **)
            super(frame: frame, signed_frame: signed_frame, function: :receive, message_id: frame[:id], encrypt: !transport_lite_mode?,
                  mandatory: true, publisher_confirm: true, return_result: true, spool: false)
          end

          def message(**)
            return @options.fetch(:frame) if transport_lite_mode?

            @options[:signed_frame] || raise(ArgumentError, 'a signed GAIA broker frame is required')
          end
        end
      end
    end
  end
end
