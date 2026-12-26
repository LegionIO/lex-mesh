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

            def initialize(role:, receiver:, worker_id:, allowed_worker_ids:, delivery_receipts: false, **)
              @role = role
              @receiver = receiver
              @worker_id = worker_id&.dup&.freeze
              @allowed = allowed_worker_ids.map { |id| id.dup.freeze }.freeze
              @delivery_receipts = delivery_receipts == true
            end

            def delivery_receipts?(**)
              @delivery_receipts
            end

            def active?(**)
              Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: @role).equal?(self)
            end

            def close!(**)
              Legion::Extensions::Mesh::Helpers::GaiaRouter.detach(session: self)
            end

            def publish_input(frame:, worker_id:, **)
              log.debug { "action=gaia_publish_input role=#{@role} target=agent" }
              unless active?
                log.debug 'action=gaia_publish_input status=skipped reason=not_started'
                return { success: false, reason: :not_started }
              end
              unless @role == :router && permitted?(worker_id)
                log.warn 'action=gaia_publish_input status=rejected reason=not_allowed'
                return { success: false, reason: :not_allowed }
              end
              unless valid_frame?(role: :agent, frame: frame, worker_id: worker_id)
                log.warn 'action=gaia_publish_input status=rejected reason=invalid_frame'
                return { success: false, reason: :invalid_frame }
              end

              publish(frame: frame, target: :agent)
            end

            def publish_output(frame:, **)
              log.debug { "action=gaia_publish_output role=#{@role} target=router" }
              unless active?
                log.debug 'action=gaia_publish_output status=skipped reason=not_started'
                return { success: false, reason: :not_started }
              end
              unless @role == :agent
                log.warn 'action=gaia_publish_output status=rejected reason=not_allowed'
                return { success: false, reason: :not_allowed }
              end
              unless valid_frame?(role: :router, frame: frame, worker_id: @worker_id)
                log.warn 'action=gaia_publish_output status=rejected reason=invalid_frame'
                return { success: false, reason: :invalid_frame }
              end

              publish(frame: frame, target: :router)
            end

            def publish_receipt(receipt:, worker_id:, **)
              return { success: false, reason: :not_started } unless active?
              return { success: false, reason: :not_allowed } unless @role == :router && delivery_receipts? && permitted?(worker_id)
              unless Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_receipt?(payload: receipt) && receipt[:worker_id] == worker_id
                return { success: false, reason: :invalid_receipt }
              end

              # The signing key can arrive after the caller's buffers change.
              snapshot = receipt.transform_values { |value| value.dup.freeze }.freeze
              publish(frame: snapshot, target: :agent)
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

              return accept_receipt(payload: payload) if payload.is_a?(Hash) && payload.key?(:kind)
              return { success: false, reason: :invalid_frame } unless Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_frame?(role: @role, payload: payload)
              return { success: false, reason: :not_allowed } unless permitted?(payload[:worker_id])

              if @role == :agent
                result = @receiver.ingest_from_payload(payload: payload, session: self)
                return { success: true } if accepted?(result, :ingested)
              else
                result = @receiver.route_outbound(payload: payload, session: self)
                return { success: true } if accepted?(result, :delivered)
                if result.is_a?(Hash) && %i[stale_session invalid_frame unmatched_reply not_started unconfirmed_delivery].include?(result[:reason])
                  return { success: false, reason: :invalid_reply }
                end
              end

              { success: false, reason: :delivery_failed }
            end

            private

            def accept_receipt(payload:)
              return { success: false, reason: :not_allowed } unless @role == :agent && delivery_receipts? && permitted?(payload[:worker_id])
              return { success: false, reason: :invalid_receipt } unless Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_receipt?(payload: payload)

              result = @receiver.confirm_delivery(payload: payload, session: self)
              return { success: true } if accepted?(result, :confirmed) && result[:success] == true

              { success: false, reason: :unconfirmed_delivery }
            end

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
              started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              source = @role == :agent ? :gaia_inbound : :gaia_outbound
              unless transport_connected? && Legion::Extensions::Mesh::Helpers::GaiaRouter.enabled?(actor: source)
                log.warn "action=gaia_publish role=#{@role} reason=no_transport"
                return { success: false, reason: :no_transport }
              end

              sender = Legion::Extensions::Mesh::Helpers::GaiaRouter.listener(role: @role)
              unless sender&.ready?
                log.warn "action=gaia_publish role=#{@role} reason=listener_not_ready"
                return { success: false, reason: :no_transport }
              end

              unless transport_lite_mode?
                signed = Legion::Extensions::Mesh::Helpers::GaiaRouter::BrokerFrame.sign(frame: frame, sender: @role)
                unless signed
                  log.warn "action=gaia_publish role=#{@role} reason=untrusted_sender"
                  return { success: false, reason: :untrusted_sender }
                end
              end

              # The signer may have waited for the key until after expiry.
              return { success: false, reason: :invalid_receipt } if frame.key?(:expires_at) && frame[:expires_at] <= Time.now.to_i

              message = if target == :agent
                          Legion::Extensions::Mesh::Transport::Messages::GaiaInboundReceive.new(frame: frame, signed_frame: signed)
                        else
                          Legion::Extensions::Mesh::Transport::Messages::GaiaOutboundReceive.new(frame: frame, signed_frame: signed)
                        end
              result = publish_message(message: message, target: target, sender: sender)
              elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
              if result[:success]
                log.info "action=gaia_publish role=#{@role} target=#{target} status=accepted elapsed_ms=#{elapsed_ms}"
              else
                log.warn "action=gaia_publish role=#{@role} target=#{target} reason=#{result[:reason]} elapsed_ms=#{elapsed_ms}"
              end
              result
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
