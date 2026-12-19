# frozen_string_literal: true

# Test doubles for the host contracts Mesh consumes. Only the standalone specs
# load this file. Keep the real transport, cryptography and settings helpers.
require 'legion/logging'
require 'legion/settings'
require 'legion/cache/helper'
require 'legion/crypt/helper'
require 'legion/data/helper'
require 'legion/json/helper'
require 'legion/transport'

module Legion
  module Extensions
    module Helpers
      module Lex
        include Legion::Logging::Helper
        include Legion::Settings::Helper
        include Legion::Cache::Helper
        include Legion::Crypt::Helper
        include Legion::Data::Helper
        include Legion::JSON::Helper
        include Legion::Transport::Helper

        def self.included(receiver)
          receiver.extend(receiver) if receiver.instance_of?(Module)
        end
      end
    end

    # The inline runner DSL passes its operation name positionally.
    module Definitions
      def definition(name, **fields)
        @definitions ||= {}
        @definitions[name] = fields
      end

      def definition_for(name, **)
        @definitions.fetch(name)
      end
    end

    module Actors
      class UnrecoverableMessageError < StandardError; end

      module RetryPolicy
        RETRY_COUNT_HEADER = 'x-retry-count'

        def self.retry_threshold(**)
          2
        end
      end

      class Every
        include Legion::Extensions::Helpers::Lex
      end

      class Subscription
        include Legion::Extensions::Helpers::Lex

        # A missing policy declaration should fail the actor assertions.
        %i[use_runner generate_task check_subtask prefetch].each do |option|
          define_singleton_method(option) do |value|
            reader = option == :prefetch ? option : :"#{option}?"
            define_method(reader) { value }
          end
        end

        def initialize(**)
          @queue = queue.new
        end

        def actor_name(**)
          self.class.name.split('::').last.gsub(/([a-z])([A-Z])/, '\1_\2').downcase
        end

        def runner_class(**)
          Legion::Extensions::Mesh::Runners.const_get(self.class.name.split('::').last, false)
        end

        def queue(**)
          Legion::Extensions::Mesh::Transport::Queues.const_get(self.class.name.split('::').last, false)
        end

        def enabled?(**) = true
        def extension_dispatch_allowed?(**) = true

        def find_function(function: nil, **)
          self.class.method_defined?(:runner_function, false) ? runner_function : function
        end

        # Broker tests supply channel doubles and exercise the real Bunny consumer.
        def prepare(**)
          @consumer = ::Bunny::Consumer.new(@queue.channel, @queue, 'mesh-spec', false, false)
        end

        def activate(**)
          @queue.subscribe_with(@consumer)
        end

        def cancel(**)
          @consumer.cancel
          @queue.channel.close
        end

        private

        def create_dedicated_channel(**)
          raise 'unmocked broker channel' unless transport_lite_mode?

          Legion::Transport::Connection.session.create_channel
        end

        def subscribe(**)
          raise 'only the in-process test transport is permitted' unless transport_lite_mode?

          @consumer = @queue.subscribe(manual_ack: false) do |delivery, properties, bytes|
            envelope = process_message(bytes, properties, delivery)
            runner_class.public_send(find_function(**envelope), **envelope)
          rescue Legion::Extensions::Actors::UnrecoverableMessageError => e
            handle_exception(e, level: :warn, operation: :reject_mesh_test_frame)
          end
        end
      end
    end
  end
end
