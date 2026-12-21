# frozen_string_literal: true

require 'base64'
require 'concurrent/hash'
require 'ed25519'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/mesh/helpers/validation'

module Legion
  module Extensions
    module Mesh
      module Helpers
        module PeerVerify
          @counter_lock = Mutex.new
          @counters = Concurrent::Hash.new

          class << self
            include Legion::JSON::Helper
            include Legion::Logging::Helper
            include Legion::Settings::Helper

            def sign_message(payload, private_key_b64, **)
              key = ::Ed25519::SigningKey.new(Base64.strict_decode64(private_key_b64))
              message_bytes = json_dump({ data: payload })
              signature = key.sign(message_bytes)
              { payload: payload, signature: Base64.strict_encode64(signature), signed_bytes: message_bytes }
            end

            def verify_message(signed_message, org_id:, **)
              peer = settings[:trusted_peers].find { |entry| entry[:org_id] == org_id }
              return { valid: false, org_id: org_id, reason: :unknown_peer } unless peer

              pub_key_b64 = peer[:public_key].delete_prefix('ed25519:')
              verify_key = ::Ed25519::VerifyKey.new(Base64.strict_decode64(pub_key_b64))
              signature = Base64.strict_decode64(signed_message[:signature])
              message_bytes = json_dump({ data: signed_message[:payload] })
              if signed_message.key?(:signed_bytes) && signed_message[:signed_bytes] != message_bytes
                return { valid: false, org_id: org_id, reason: :invalid_signature }
              end

              verify_key.verify(signature, message_bytes)
              { valid: true, org_id: org_id }
            rescue ::Ed25519::VerifyError => e
              handle_exception(e, level: :warn, operation: :verify_peer_signature)
              { valid: false, org_id: org_id, reason: :invalid_signature }
            rescue ArgumentError => e
              handle_exception(e, level: :warn, operation: :decode_peer_signature)
              { valid: false, org_id: org_id, reason: :error }
            end

            def check_rate_limit(org_id, **)
              peer = settings[:trusted_peers].find { |entry| entry[:org_id] == org_id }
              limit = settings[:peer_rate_limit]
              limit = peer[:rate_limit] if peer&.key?(:rate_limit)
              window = settings[:peer_rate_window]
              Legion::Extensions::Mesh::Helpers::Validation.validate_count!(value: limit, key: :peer_rate_limit)
              Legion::Extensions::Mesh::Helpers::Validation.validate_duration!(value: window, key: :peer_rate_window)

              @counter_lock.synchronize do
                now = Time.now.utc
                counter = @counters[org_id]
                @counters[org_id] = counter = { count: 0, window_start: now } if counter.nil? || now - counter[:window_start] > window
                counter[:count] += 1
                return { allowed: true, remaining: limit - counter[:count] } if counter[:count] <= limit

                { allowed: false, error: :rate_limited, org_id: org_id }
              end
            end

            def reset_counters!(**)
              @counter_lock.synchronize { @counters.clear }
            end
          end
        end
      end
    end
  end
end
