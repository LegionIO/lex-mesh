# frozen_string_literal: true

require 'timeout'
require 'legion/extensions/mesh/helpers/gaia_router/broker_frame'
require 'legion/extensions/mesh/helpers/gaia_router/delivery_error'
require 'legion/extensions/mesh/transport/messages/gaia_inbound_receive'
require 'legion/extensions/mesh/transport/messages/gaia_outbound_receive'

module Legion
  module Extensions
    module Mesh
      module Helpers
        module GaiaRouter
          class Session
            include Legion::Transport::Helper
            include Legion::Settings::Helper

            attr_reader :role, :worker_id

            def initialize(role:, receiver:, worker_id:, allowed_worker_ids:, **)
              @role = role
              @receiver = receiver
              @worker_id = worker_id&.dup&.freeze
              @allowed = allowed_worker_ids.map { |id| id.dup.freeze }.freeze
            end

            def active?(**)
              Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: @role).equal?(self)
            end

            def close!(**)
              Legion::Extensions::Mesh::Helpers::GaiaRouter.detach(session: self)
            end

            def publish_input(frame:, worker_id:, **)
              return { success: false, reason: :not_started } unless active?
              return { success: false, reason: :not_allowed } unless @role == :router && permitted?(worker_id)
              return { success: false, reason: :invalid_frame } unless valid_frame?(role: :agent, frame: frame, worker_id: worker_id)

              publish(frame: frame, target: :agent)
            end

            def publish_output(frame:, **)
              return { success: false, reason: :not_started } unless active?
              return { success: false, reason: :not_allowed } unless @role == :agent
              return { success: false, reason: :invalid_frame } unless valid_frame?(role: :router, frame: frame, worker_id: @worker_id)

              publish(frame: frame, target: :router)
            end

            def broker_configured?(**)
              return Legion::Extensions::Mesh::Helpers::GaiaRouter::BrokerFrame.configured?(worker_id: @worker_id) if @role == :agent

              config = settings[:gaia_router]
              return false unless config.is_a?(Hash) && config[:worker_fingerprints].is_a?(Hash)

              config[:worker_fingerprints].each_key.any? do |id|
                permitted?(id.to_s) && Legion::Extensions::Mesh::Helpers::GaiaRouter::BrokerFrame.configured?(worker_id: id.to_s)
              end
            end

            def accept(payload:, delivery:, **)
              return { success: false, reason: :not_started } unless active?
              unless delivery && Legion::Extensions::Mesh::Helpers::GaiaRouter.listener(role: @role, delivery: delivery)
                return { success: false, reason: :unauthorized }
              end

              return { success: false, reason: :invalid_frame } unless Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_frame?(role: @role, payload: payload)
              return { success: false, reason: :not_allowed } unless permitted?(payload[:worker_id])

              if @role == :agent
                result = @receiver.ingest_from_payload(payload: payload, session: self)
                return { success: true } if accepted?(result, :ingested)
              else
                result = @receiver.route_outbound(payload: payload, session: self)
                return { success: true } if accepted?(result, :delivered)
                if result.is_a?(Hash) && %i[stale_session invalid_frame unmatched_reply not_started].include?(result[:reason])
                  return { success: false, reason: :invalid_reply }
                end
              end

              { success: false, reason: :delivery_failed }
            end

            private

            def accepted?(result, field)
              result.is_a?(Hash) && result[field] == true && result[:success] != false && !result[:error]
            end

            def permitted?(id)
              return @worker_id == id if @role == :agent

              @allowed.empty? || @allowed.include?(id)
            end

            def valid_frame?(role:, frame:, worker_id:)
              Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_frame?(role: role, payload: frame) && frame[:worker_id] == worker_id
            end

            def publish(frame:, target:)
              source = @role == :agent ? :gaia_inbound : :gaia_outbound
              unless transport_connected? && Legion::Extensions::Mesh::Helpers::GaiaRouter.enabled?(config: settings, actor: source)
                return { success: false, reason: :no_transport }
              end

              sender = Legion::Extensions::Mesh::Helpers::GaiaRouter.listener(role: @role)
              return { success: false, reason: :no_transport } unless sender&.ready?

              unless transport_lite_mode?
                signed = Legion::Extensions::Mesh::Helpers::GaiaRouter::BrokerFrame.sign(frame: frame, sender: @role)
                return { success: false, reason: :untrusted_sender } unless signed
              end

              message = if target == :agent
                          Legion::Extensions::Mesh::Transport::Messages::GaiaInboundReceive.new(frame: frame, signed_frame: signed)
                        else
                          Legion::Extensions::Mesh::Transport::Messages::GaiaOutboundReceive.new(frame: frame, signed_frame: signed)
                        end
              publish_message(message: message, target: target, sender: sender)
            end

            def publish_message(message:, target:, sender:)
              if transport_lite_mode?
                listener = Legion::Extensions::Mesh::Helpers::GaiaRouter.listener(role: target)
                proof = listener&.authorize_local(message: message, sender: self)
                return { success: false, reason: :no_transport } unless proof
              end

              # Signing can block on Vault. Never publish for an attachment
              # revoked or replaced while its key was being loaded.
              current = Legion::Extensions::Mesh::Helpers::GaiaRouter.listener(role: @role)
              return { success: false, reason: :not_started } unless active? && current.equal?(sender) && sender.ready?

              result = message.publish
              accepted = result.is_a?(Hash) && result[:accepted] == true && result[:status] == :accepted
              return { success: true } if accepted

              { success: false, reason: :publish_failed }
            rescue Legion::Transport::EncryptionNotReady, Legion::Transport::PayloadTooLarge, IOError, SystemCallError, Timeout::Error => e
              handle_exception(Legion::Extensions::Mesh::Helpers::GaiaRouter::DeliveryError.new(exception: e),
                               level: :warn, operation: :publish_gaia_frame)
              { success: false, reason: :publish_failed }
            ensure
              listener.revoke_local(proof: proof) if proof && !accepted
            end
          end
        end
      end
    end
  end
end
