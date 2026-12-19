# frozen_string_literal: true

module Legion
  module Extensions
    module Mesh
      module Helpers
        module GaiaRouter
          # Never pass a provider's frame, parser data or exception chain to logs.
          class DeliveryError < StandardError
            def self.sanitized(exception:, **)
              # Do not clone a provider exception. It can retain receiver data,
              # a nested cause and deliberately supplied backtrace strings.
              type = [Legion::Extensions::Actors::UnrecoverableMessageError, NoMethodError, FrozenError, ArgumentError, TypeError,
                      KeyError, IndexError, NameError, RangeError, NotImplementedError, RuntimeError].find { |category| exception.is_a?(category) }
              return new(exception: exception) unless type

              error = type.new('GAIA frame processing failed')
              frame = caller_locations(1, 1).first
              error.set_backtrace(["#{File.basename(frame.path)}:#{frame.lineno}:in '#{frame.base_label}'"])
              error
            end

            def initialize(exception:, **)
              super("GAIA frame transport failed (#{exception.class.name})")
              frame = caller_locations(1, 1).first
              set_backtrace(["#{File.basename(frame.path)}:#{frame.lineno}:in '#{frame.base_label}'"])
            end
          end
        end
      end
    end
  end
end
