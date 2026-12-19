# frozen_string_literal: true

require 'legion/extensions/mesh/helpers/policy'

module Legion
  module Extensions
    module Mesh
      module Helpers
        class PendingRequests
          def initialize(default_ttl: nil, **)
            @default_ttl = default_ttl
            @requests = {}
            @mutex = Mutex.new
          end

          def register(correlation_id:, callback:, ttl: nil, responder_id: nil, **)
            duration = ttl.nil? ? @default_ttl : ttl
            duration = Legion::Extensions::Mesh::Helpers::Policy.preferences[:query_ttl] if duration.nil?
            unless duration.is_a?(Numeric) && duration.real? && duration.finite? && !duration.negative?
              raise ArgumentError, 'request ttl must be a finite nonnegative number'
            end

            @mutex.synchronize do
              @requests[correlation_id] = {
                callback:      callback,
                responder_id:  responder_id.nil? ? nil : responder_id.to_s.dup.freeze,
                registered_at: Time.now,
                ttl:           duration
              }
            end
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

          def pending?(correlation_id:, **)
            @mutex.synchronize { @requests.key?(correlation_id) }
          end

          def pending_count
            @mutex.synchronize { @requests.size }
          end

          def expire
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
