# frozen_string_literal: true

require 'concurrent/hash'
require 'legion/transport'
require 'legion/extensions/mesh/settings'
require 'legion/extensions/mesh/helpers/gaia_router/session'

module Legion
  module Extensions
    module Mesh
      module Helpers
        # GAIA attaches before the host builds extensions. Only the host's
        # matching literal actor may hand a delivery to that bridge instance.
        module GaiaRouter
          WORKER_ID = /\A[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}\z/
          ROUTE_TOKEN = /\A[0-9a-f]{64}\z/
          INPUT_FIELDS = %i[id content content_type channel_id channel_capabilities device_context session_continuity_id
                            auth_context metadata received_at principal_id worker_id route_token routed_at].freeze
          OUTPUT_FIELDS = %i[id content content_type channel_id in_reply_to session_continuity_id channel_hints
                             metadata created_at worker_id route_token].freeze
          RECEIPT_FIELDS = %i[kind id worker_id in_reply_to binding response_id expires_at].freeze

          @lock = Mutex.new
          @sessions = Concurrent::Hash.new
          @consumers = Concurrent::Hash.new

          class << self
            include Legion::Settings::Helper
            include Legion::Logging::Helper

            def valid_worker_id?(worker_id:, **)
              worker_id.is_a?(String) && worker_id.ascii_only? && WORKER_ID.match?(worker_id) &&
                !worker_id.end_with?('.') && !worker_id.include?('..')
            end

            def enabled?(actor:, **)
              config = settings
              return false if config[:enabled] == false || (config.key?(:workers) && !config[:workers].to_i.positive?)

              # Per-runner options are optional host overrides, including an explicit false.
              options = config[:runners]&.[](actor)
              return false if options && options[:enabled] == false
              return options[:remote_invocable] == true if options && !options[:remote_invocable].nil?

              config[:remote_invocable] != false
            end

            def attach(role:, receiver:, worker_id: nil, allowed_worker_ids: [], delivery_receipts: false, **)
              raise ArgumentError, 'unknown GAIA role' unless %i[agent router].include?(role)
              raise ArgumentError, 'missing GAIA receiver' unless receiver
              raise ArgumentError, 'invalid GAIA worker' if role == :agent && !valid_worker_id?(worker_id: worker_id)
              unless allowed_worker_ids.is_a?(Array) && allowed_worker_ids.all? { |id| valid_worker_id?(worker_id: id) }
                raise ArgumentError, 'invalid GAIA worker allowlist'
              end

              started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              log.debug { "action=gaia_attach role=#{role} allowed_workers=#{allowed_worker_ids.size}" }
              attached = @lock.synchronize do
                raise ArgumentError, 'GAIA role already attached' if @sessions.key?(role)

                @sessions[role] = Legion::Extensions::Mesh::Helpers::GaiaRouter::Session.new(
                  role: role, receiver: receiver, worker_id: worker_id, allowed_worker_ids: allowed_worker_ids,
                  delivery_receipts: delivery_receipts
                )
              end
              elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
              log.info "action=gaia_attach role=#{role} status=attached elapsed_ms=#{elapsed_ms}"
              attached
            end

            def session(role:, **)
              @lock.synchronize { @sessions[role] }
            end

            # Revocation is nonblocking. The host owns cancellation and draining
            # after GAIA has released its shutdown locks.
            def detach(session:, **)
              @lock.synchronize do
                return false unless @sessions[session.role].equal?(session)

                @sessions.delete(session.role)
              end
              log.info "action=gaia_detach role=#{session.role} status=detached"
              true
            end

            # A loaded extension can be configured for many workers. These queues
            # carry ordered, private traffic for exactly one bridge per direction.
            def claim(role:, actor:, delivery:, **)
              @lock.synchronize do
                current = @sessions[role]
                return unless current && !@consumers.key?(role)

                @consumers[role] = { actor: actor, session: current, delivery: delivery }
                current
              end
            end

            def release(role:, actor:, **)
              @lock.synchronize do
                entry = @consumers[role]
                @consumers.delete(role) if entry && entry[:actor].equal?(actor)
              end
            end

            def listener(role:, delivery: nil, **)
              @lock.synchronize do
                entry = @consumers[role]
                next unless entry && entry[:session].equal?(@sessions[role])
                next if delivery && !entry[:delivery].equal?(delivery)

                entry[:actor]
              end
            end

            def receive(role:, delivery:, payload:, **)
              actor = listener(role: role, delivery: delivery) if delivery
              unless actor
                log.warn "action=gaia_receive role=#{role} status=rejected reason=unauthorized"
                return { success: false, reason: :unauthorized }
              end

              actor.accept(payload: payload, delivery: delivery)
            end

            def valid_frame?(role:, payload:, **)
              return false unless payload.is_a?(Hash) && payload.keys.all?(Symbol)
              return false unless valid_worker_id?(worker_id: payload[:worker_id])
              return false unless digest?(payload[:route_token])
              return false unless label?(payload[:id]) && label?(payload[:channel_id]) && !payload[:content].nil?
              return false unless payload[:metadata].nil? || payload[:metadata].is_a?(Hash)

              case role
              when :agent then valid_input?(payload)
              when :router then valid_output?(payload)
              else false
              end
            end

            # Receipts correlate one completed delivery. No text, identity,
            # route token or destination can be supplied by this operation.
            def valid_receipt?(payload:, **)
              return false unless payload.is_a?(Hash) && payload.size == RECEIPT_FIELDS.size && (payload.keys - RECEIPT_FIELDS).empty?
              return false unless payload[:kind] == Legion::Extensions::Mesh::Transport::Messages::GaiaInboundReceive::RECEIPT_KIND
              return false unless valid_worker_id?(worker_id: payload[:worker_id]) && digest?(payload[:binding])
              return false unless payload[:expires_at].is_a?(Integer) && payload[:expires_at] > Time.now.to_i

              receipt_id?(payload[:id], 512) && receipt_id?(payload[:in_reply_to], 512) && receipt_id?(payload[:response_id], 256)
            end

            private

            def receipt_id?(value, limit)
              value.is_a?(String) && value.bytesize.between?(1, limit) && value.valid_encoding? &&
                (value.encoding == Encoding::UTF_8 || value.ascii_only?) &&
                !value.match?(/[[:cntrl:]]|\A[[:space:]]|[[:space:]]\z/)
            end

            def digest?(value)
              value.is_a?(String) && value.ascii_only? && ROUTE_TOKEN.match?(value)
            end

            def valid_input?(payload)
              return false unless (payload.keys - INPUT_FIELDS).empty? && label?(payload[:received_at]) && label?(payload[:routed_at])
              return false unless payload.values_at(:auth_context, :device_context).compact.all?(Hash)

              capabilities = payload.fetch(:channel_capabilities, [])
              capabilities.is_a?(Array) && capabilities.all? { |item| label?(item) }
            end

            def valid_output?(payload)
              (payload.keys - OUTPUT_FIELDS).empty? && label?(payload[:in_reply_to]) &&
                (payload[:channel_hints].nil? || payload[:channel_hints].is_a?(Hash))
            end

            def label?(value)
              (value.is_a?(String) || value.is_a?(Symbol)) && !value.to_s.strip.empty?
            end
          end
        end
      end
    end
  end
end
