# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'legion/extensions/mesh/helpers/validation'

module Legion
  module Extensions
    module Mesh
      module Helpers
        class PendingRequests
          include Legion::Settings::Helper

          Owner = ::Data.define(:client_name, :listeners, :requests)
          @host = Concurrent::AtomicReference.new
          private_constant :Owner

          # A sender may register before the first listener finishes binding.
          # A different node starts a fresh lifetime; pooled listeners re-attach.
          class << self
            def hosted(client_name:, listener: nil, **)
              name = client_name.to_s
              previous = nil
              owner = @host.update do |current| # rubocop:disable ThreadSafety/ClassInstanceVariable
                previous = current
                if current.nil? || current.client_name != name
                  Owner.new(name.dup.freeze, [listener].compact.freeze, new)
                elsif listener && !current.listeners.include?(listener)
                  current.with(listeners: (current.listeners + [listener]).freeze)
                else
                  current
                end
              end
              # The update block can retry. Retire only the owner actually replaced.
              previous.requests.retire! if previous && !previous.requests.equal?(owner.requests)
              owner.requests
            end

            def detach!(listener:, **)
              previous = nil
              owner = @host.update do |current| # rubocop:disable ThreadSafety/ClassInstanceVariable
                previous = current
                next current unless listener && current && current.listeners.include?(listener)

                remaining = current.listeners.reject { |token| token.equal?(listener) }
                current.with(listeners: remaining.freeze) unless remaining.empty?
              end
              previous.requests.retire! if previous && owner.nil?
            end
          end

          def initialize(default_ttl: nil, **)
            @default_ttl = default_ttl
            @requests = {}
            @mutex = Mutex.new
          end

          def register(correlation_id:, callback:, ttl: nil, responder_id: nil, **)
            duration = ttl.nil? ? @default_ttl : ttl
            if duration.nil?
              duration = settings[:preferences][:query_ttl]
              Legion::Extensions::Mesh::Helpers::Validation.validate_duration!(value: duration, key: :query_ttl)
            end
            Legion::Extensions::Mesh::Helpers::Validation.validate_ttl!(value: duration, key: :request_ttl)

            @mutex.synchronize do
              return false if @retired

              @requests[correlation_id] = {
                callback:      callback,
                responder_id:  responder_id.nil? ? nil : responder_id.to_s.dup.freeze,
                registered_at: Time.now,
                ttl:           duration
              }
            end
          end

          def retire!(**)
            @mutex.synchronize do
              @retired = true
              @requests.clear
            end
            nil
          end

          def active?(**)
            @mutex.synchronize { !@retired }
          end

          def resolve(correlation_id:, result:, responder_id: nil, **)
            entry = @mutex.synchronize do
              pending = @requests[correlation_id]
              next unless pending
              next if pending[:responder_id] && pending[:responder_id] != responder_id.to_s

              @requests.delete(correlation_id)
            end
            return false unless entry
            return false if Time.now - entry[:registered_at] >= entry[:ttl]

            yield if block_given?
            entry[:callback]&.call(result)
            true
          end

          def cancel!(correlation_id:, **)
            @mutex.synchronize { !@requests.delete(correlation_id).nil? }
          end

          def pending?(correlation_id:, **)
            @mutex.synchronize { @requests.key?(correlation_id) }
          end

          def pending_count(**)
            @mutex.synchronize { @requests.size }
          end

          def expire(**)
            now = Time.now
            expired = []
            @mutex.synchronize do
              @requests.each do |id, entry|
                next unless now - entry[:registered_at] >= entry[:ttl]

                expired << id
              end
              expired.each { |id| @requests.delete(id) }
            end
            expired
          end
        end
      end
    end
  end
end
