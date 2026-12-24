# frozen_string_literal: true

require 'digest/sha2'
require 'legion/crypt'
require 'legion/extensions/mesh/helpers/gaia_router'
require 'legion/extensions/mesh/helpers/validation'
require 'legion/extensions/mesh/transport/gaia_router_owner'

module Legion
  module Extensions
    module Mesh
      module Transport
        # The host owns the callback, retries and acknowledgement policy. It
        # constructs pooled subscriptions without consulting enabled? first.
        module GaiaSubscription
          def initialize(**)
            unless enabled?
              log.debug { "action=gaia_subscribe role=#{role} status=skipped reason=disabled_or_unavailable" }
              return
            end

            @delivery = Object.new.freeze
            @session = Legion::Extensions::Mesh::Helpers::GaiaRouter.claim(role: role, actor: self, delivery: @delivery)
            unless @session
              log.debug { "action=gaia_subscribe role=#{role} status=skipped reason=no_claim" }
              return
            end

            @proofs = {}
            @lock = Mutex.new
            @dedicated_channel = create_dedicated_channel
            super
          ensure
            cancel if @session && !@queue
          end

          def enabled?(**)
            return false unless super() && transport_connected?
            return false unless Legion::Extensions::Mesh::Helpers::GaiaRouter.enabled?(actor: actor_name.to_sym)

            session = Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: role)
            !session.nil? && (transport_lite_mode? || session.broker_configured?)
          end

          def ready?(**)
            @active == true && @activated == true && current? && channels_open?
          end

          def subscription_channel(**)
            @dedicated_channel
          end

          def prepare(**)
            return unless current? && @queue
            return if @prepared && channels_open?

            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            log.debug { "action=gaia_prepare role=#{role} lite=#{transport_lite_mode?}" }
            @prepared = false
            @consumer = nil
            @dedicated_channel = create_dedicated_channel
            if transport_lite_mode?
              @queue = queue.new unless @queue.channel.equal?(@dedicated_channel)
              @dedicated_channel.prefetch(prefetch)
            else
              claim_reply_address if role == :router
              super()
              return unless @consumer
            end
            bind_live_queue
            @prepared = channels_open?
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.debug { "action=gaia_prepare role=#{role} prepared=#{@prepared} elapsed_ms=#{elapsed_ms}" }
            @prepared
          ensure
            cancel if @session && !@prepared
          end

          def activate(**)
            return unless current? && @prepared && !@active

            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            prepare unless channels_open?
            return unless @prepared && @session

            @active = true
            if transport_lite_mode?
              # InProcess has no Bunny consumer or subscribe_with. Use the
              # inherited, framework-managed single subscription path.
              subscribe
            else
              super()
            end
            @activated = !@consumer.nil? && @queue.channel.open?
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            if @activated
              log.info "action=gaia_subscribe role=#{role} status=active elapsed_ms=#{elapsed_ms}"
            else
              log.warn "action=gaia_subscribe role=#{role} status=failed elapsed_ms=#{elapsed_ms}"
            end
            @activated
          ensure
            # A failed activation never enters the host's shutdown list.
            cancel if @session && !@activated
          end

          def cancel(**)
            # LegionIO 1.9.61+ waits for every pooled actor, including workers
            # that never claimed a session. Close their callback admission too.
            callback_aware = Legion::Extensions::Actors::Subscription.method_defined?(:wait_for_callbacks)
            return super() if callback_aware && !@session
            return true unless @session

            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            @active = false
            if callback_aware || (@activated && !transport_lite_mode?)
              super()
            else
              @consumer&.cancel if transport_lite_mode?
              @dedicated_channel.close if @dedicated_channel&.open?
            end
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.info "action=gaia_cancel role=#{role} status=stopped elapsed_ms=#{elapsed_ms}"
            true
          ensure
            begin
              release_reply_address
            ensure
              Legion::Extensions::Mesh::Helpers::GaiaRouter.release(role: role, actor: self)
              @session = nil
              @lock&.synchronize { @proofs.clear }
            end
          end

          def authorize_local(message:, sender:, **)
            source = role == :agent ? :router : :agent
            session = @session
            return unless @active && current? && transport_lite_mode?
            return unless sender && Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: source).equal?(sender)

            payload = message.message
            return false if role == :agent && payload[:worker_id] != session.worker_id
            return false if payload.key?(:kind) && !(session.delivery_receipts? && sender.delivery_receipts?)

            key = Digest::SHA256.digest(json_dump(payload))
            limit = settings[:gaia_router][:max_pending]
            Legion::Extensions::Mesh::Helpers::Validation.validate_capacity!(
              value: limit, key: :max_pending, ceiling: Legion::Extensions::Mesh::MAX_LOCAL_PROOFS
            )
            # Never evict an outstanding single-use proof to make room.
            @lock.synchronize do
              return false if @proofs.size >= limit || @proofs.key?(key)

              @proofs[key] = sender
              key
            end
          end

          def revoke_local(proof:, **)
            @lock.synchronize { @proofs.delete(proof) }
            nil
          end

          def accept(payload:, delivery:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            session = @session
            unless @active && current? && @delivery.equal?(delivery)
              log.debug { "action=gaia_deliver role=#{role} status=skipped reason=inactive" }
              return { success: false, reason: :inactive }
            end

            result = session.accept(payload: payload, delivery: delivery)
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            if result[:success]
              log.info "action=gaia_deliver role=#{role} status=accepted elapsed_ms=#{elapsed_ms}"
              return result
            end

            log.warn "action=gaia_deliver role=#{role} status=rejected reason=#{result[:reason]} elapsed_ms=#{elapsed_ms}"
            raise IOError, 'GAIA output delivery failed' if result[:reason] == :delivery_failed && role == :router && !transport_lite_mode?

            raise Legion::Extensions::Actors::UnrecoverableMessageError, 'GAIA frame rejected'
          rescue IOError, SystemCallError, Timeout::Error => e
            handle_exception(Legion::Extensions::Mesh::Helpers::GaiaRouter::DeliveryError.new(exception: e),
                             level: :warn, operation: :deliver_gaia_frame, handled: false)
            raise IOError, 'GAIA output delivery failed', cause: nil if role == :router && !transport_lite_mode?

            raise Legion::Extensions::Actors::UnrecoverableMessageError, 'GAIA frame delivery failed', cause: nil
          rescue NotImplementedError, StandardError => e
            raise Legion::Extensions::Mesh::Helpers::GaiaRouter::DeliveryError.sanitized(exception: e), cause: nil
          end

          private

          # Keep the inherited queue constructor and prepare on the same
          # connection. Publisher channels from the temporary pool may be swept.
          def create_dedicated_channel(ownership: false, **)
            return @dedicated_channel if !ownership && @dedicated_channel&.open?

            super()
          end

          def channels_open?
            return false unless @dedicated_channel&.open?

            role != :router || transport_lite_mode? || @owner_channel&.open? == true
          end

          # The ownership channel is on the receiving connection and outlives
          # cancellation of the data channel. No other router can start taking
          # replies until the previous subscription has stopped.
          def claim_reply_address
            return if @owner && @owner_channel.open? && @owner_channel.connection.equal?(@dedicated_channel.connection)

            release_reply_address
            @owner_channel = create_dedicated_channel(ownership: true)
            raise IOError, 'GAIA router connection changed during prepare' unless @owner_channel.connection.equal?(@dedicated_channel.connection)

            @owner = Legion::Extensions::Mesh::Transport::GaiaRouterOwner.new(channel: @owner_channel, tenant_id: @queue.tenant_id)
          end

          def release_reply_address
            @owner.delete if @owner && @owner_channel.open?
          ensure
            @owner = nil
            @owner_channel.close if @owner_channel&.open?
            @owner_channel = nil
          end

          def bind_live_queue
            exchange = if role == :agent
                         Legion::Transport::Exchanges::Agent.new(channel: @dedicated_channel, tenant_id: @queue.tenant_id)
                       else
                         Legion::Extensions::Mesh::Transport::Exchanges::Gaia.new(channel: @dedicated_channel, tenant_id: @queue.tenant_id)
                       end
            key = role == :agent ? "agent.#{@session.worker_id}" : 'gaia.outbound'
            @queue.bind(exchange, routing_key: key)
          end

          def current?
            @session&.active? && enabled? && extension_dispatch_allowed? && (!@active || channels_open?)
          end

          # Subscription calls this protocol with three positional arguments.
          def process_message(message, metadata, delivery_info, **)
            log.debug { "action=gaia_decode role=#{role} active=#{@active == true}" }
            unless current? && @active && correct_route?(delivery_info, metadata)
              log.warn "action=gaia_decode role=#{role} reason=inactive_or_misrouted"
              raise Legion::Extensions::Actors::UnrecoverableMessageError, 'Inactive or misrouted GAIA delivery'
            end

            if transport_lite_mode?
              sender = @lock.synchronize { @proofs.delete(Digest::SHA256.digest(message)) }
              unless sender&.active?
                log.warn "action=gaia_decode role=#{role} reason=unverified_local_delivery"
                raise Legion::Extensions::Actors::UnrecoverableMessageError, 'Unverified local GAIA delivery'
              end

              payload = json_load(message)
            else
              # Do not merge headers or run generic task decoding on a private
              # frame. Neither an outer field nor an AMQP header can supply identity.
              payload = Legion::Extensions::Mesh::Helpers::GaiaRouter::BrokerFrame.open(
                message: message, metadata: metadata, sender: role == :agent ? :router : :agent, tenant_id: @queue.tenant_id
              )
              unless payload
                log.warn "action=gaia_decode role=#{role} reason=unauthenticated_frame"
                raise Legion::Extensions::Actors::UnrecoverableMessageError, 'Unauthenticated GAIA frame'
              end
            end

            { payload: payload, delivery: @delivery }
          rescue Legion::JSON::ParseError, OpenSSL::Cipher::CipherError => e
            handle_exception(Legion::Extensions::Mesh::Helpers::GaiaRouter::DeliveryError.new(exception: e),
                             level: :warn, operation: :decode_gaia_frame, handled: false)
            raise Legion::Extensions::Actors::UnrecoverableMessageError, 'Invalid GAIA frame', cause: nil
          rescue NotImplementedError, StandardError => e
            raise Legion::Extensions::Mesh::Helpers::GaiaRouter::DeliveryError.sanitized(exception: e), cause: nil
          end

          # The host's single-subscription Lite path passes the body in the
          # metadata slot. Propagate a sanitized defect to the local publisher
          # instead of treating private frame bytes as an AMQP header collection.
          def reject_or_retry(delivery_info, metadata, payload, **)
            raise if transport_lite_mode?

            super(delivery_info, metadata, payload)
          end

          def correct_route?(delivery, metadata)
            # Framework retries preserve the encrypted body and use the actual
            # queue name on the default exchange, including its tenant prefix.
            unless transport_lite_mode?
              return false unless metadata.headers.is_a?(Hash)

              header = Legion::Extensions::Actors::RetryPolicy::RETRY_COUNT_HEADER
              attempt = metadata.headers.fetch(header) { metadata.headers.fetch(header.to_sym, 0) }
              return false unless attempt.is_a?(Integer) && attempt.between?(0, Legion::Extensions::Actors::RetryPolicy.retry_threshold)
              return role == :router && delivery.exchange == '' && delivery.routing_key == @queue.name if attempt.positive?
            end

            name = role == :agent ? 'agent' : 'gaia'
            key = role == :agent ? "agent.#{@session.worker_id}" : 'gaia.outbound'
            delivery.routing_key == key && delivery.exchange == Legion::Transport::TenantTopology.exchange_name(name, tenant_id: @queue.tenant_id)
          end
        end
      end
    end
  end
end
