# frozen_string_literal: true

require 'base64'
require 'digest/sha2'
require 'legion/crypt'
require 'legion/crypt/ed25519'
require 'legion/json/helper'
require 'legion/extensions/mesh/settings'
require 'legion/transport/tenant_topology'
require 'legion/extensions/mesh/helpers/gaia_router/delivery_error'

module Legion
  module Extensions
    module Mesh
      module Helpers
        module GaiaRouter
          # A cluster secret authenticates cluster membership, not the sending
          # role. Pin separate signing identities for the router and each worker.
          module BrokerFrame
            KEY = /\A[0-9a-f]{64}\z/
            SIGNATURE = /\A[0-9a-f]{128}\z/
            FIELDS = %i[worker_id public_key signature bytes].freeze

            class << self
              include Legion::Logging::Helper
              include Legion::Settings::Helper
              include Legion::JSON::Helper

              def configured?(worker_id:, **)
                return false unless Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_worker_id?(worker_id: worker_id)

                config = settings[:gaia_router]
                return false unless config.is_a?(Hash) && config[:worker_fingerprints].is_a?(Hash)
                return false unless Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_worker_id?(worker_id: config[:signing_key_id])
                return false unless valid_key?(config[:router_fingerprint])

                worker_key = config[:worker_fingerprints][worker_id.to_sym]
                valid_key?(worker_key) && worker_key != config[:router_fingerprint] &&
                  config[:worker_fingerprints].values.count(worker_key) == 1
              end

              def sign(frame:, sender:, **)
                worker_id = frame.fetch(:worker_id)
                return unless configured?(worker_id: worker_id)

                private_key = Legion::Crypt::Ed25519.load_private_key(agent_id: settings[:gaia_router][:signing_key_id])
                return unless private_key.is_a?(String) && private_key.bytesize == 32

                public_key = ::Ed25519::SigningKey.new(private_key).verify_key.to_bytes
                return unless trusted?(sender: sender, public_key: public_key, worker_id: worker_id)

                bytes = json_dump(frame)
                signed = transcript(bytes: bytes, sender: sender, worker_id: worker_id, tenant_id: nil)
                signature = Legion::Crypt::Ed25519.sign(signed, private_key)
                { worker_id: worker_id, public_key: public_key.unpack1('H*'), signature: signature.unpack1('H*'), bytes: bytes }
              end

              def open(message:, metadata:, sender:, tenant_id:, **)
                return unless metadata.content_type == 'application/json' && metadata.content_encoding == 'encrypted/cs'
                return unless metadata.headers.is_a?(Hash)

                iv = metadata.headers['iv'] || metadata.headers[:iv]
                return unless encrypted?(message, iv)

                envelope = json_load(Legion::Crypt.decrypt(message, iv))
                return unless valid_envelope?(envelope)

                worker_id = envelope[:worker_id]
                return unless configured?(worker_id: worker_id)

                key = [envelope[:public_key]].pack('H*')
                return unless trusted?(sender: sender, public_key: key, worker_id: worker_id)

                signed = transcript(bytes: envelope[:bytes], sender: sender, worker_id: worker_id, tenant_id: tenant_id)
                return unless Legion::Crypt::Ed25519.verify(signed, [envelope[:signature]].pack('H*'), key)

                # Decode only the exact bytes verified above. No independent
                # body, headers or delivery metadata can replace any field.
                payload = json_load(envelope[:bytes])
                payload if payload.is_a?(Hash) && payload[:worker_id] == worker_id
              end

              private

              def valid_key?(value)
                value.is_a?(String) && value.ascii_only? && KEY.match?(value)
              end

              def valid_envelope?(value)
                return false unless value.is_a?(Hash) && value.size == FIELDS.size && (value.keys - FIELDS).empty?
                return false unless value[:bytes].is_a?(String) && valid_key?(value[:public_key])
                return false unless Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_worker_id?(worker_id: value[:worker_id])

                signature = value[:signature]
                signature.is_a?(String) && signature.ascii_only? && SIGNATURE.match?(signature)
              end

              def encrypted?(message, vector)
                return false unless message.is_a?(String) && message.ascii_only? && vector.is_a?(String) && vector.ascii_only? && vector.bytesize == 16
                return false unless message.bytesize <= Legion::Transport::Message.max_payload_bytes

                scheme, ciphertext, tag = message.split(':', 3)
                return false unless scheme == Legion::Crypt::Cipher::AUTHENTICATED_PREFIX && ciphertext && tag&.bytesize == 24

                Base64.strict_decode64(vector).bytesize == 12 && Base64.strict_decode64(tag).bytesize == 16 && !Base64.strict_decode64(ciphertext).empty?
              rescue ArgumentError => e
                handle_exception(Legion::Extensions::Mesh::Helpers::GaiaRouter::DeliveryError.new(exception: e),
                                 level: :warn, operation: :validate_gaia_ciphertext)
                false
              end

              def trusted?(sender:, public_key:, worker_id:)
                config = settings[:gaia_router]
                expected = sender == :router ? config[:router_fingerprint] : config[:worker_fingerprints][worker_id.to_sym]
                Digest::SHA256.hexdigest(public_key) == expected
              end

              def transcript(bytes:, sender:, worker_id:, tenant_id:)
                exchange = sender == :router ? 'agent' : 'gaia'
                address = sender == :router ? "agent.#{worker_id}" : 'gaia.outbound'
                scoped = Legion::Transport::TenantTopology.exchange_name(exchange, tenant_id: tenant_id)
                ['legion.mesh.gaia.v1', sender.to_s, scoped, address, worker_id, bytes].join("\0")
              end
            end
          end
        end
      end
    end
  end
end
