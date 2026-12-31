# frozen_string_literal: true

require 'securerandom'
require 'legion/settings/helper'
require 'legion/transport'
require 'legion/extensions/mesh/helpers/pending_requests'
require 'legion/extensions/mesh/helpers/validation'
require 'legion/extensions/mesh/helpers/preference_profile'
require 'legion/extensions/mesh/transport/messages/preference_query'
require 'legion/extensions/mesh/transport/messages/preference_response'

module Legion
  module Extensions
    module Mesh
      module Runners
        module Preferences
          include Legion::Settings::Helper
          include Legion::Transport::Helper
          extend self

          # Standalone clients have no host DSL; discovery supplies it when hosted.
          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :query_preferences,
                       desc:    'Query a peer asynchronously and return immediate defaults.',
                       inputs:  {
                         target_agent_id: { type: :string, required: true },
                         domains:         { type: :array, required: false },
                         callback:        { type: :object, required: false },
                         ttl:             { type: :number, required: false }
                       },
                       outputs: {
                         success:        { type: :boolean },
                         source:         { type: :symbol },
                         profile:        { type: :hash },
                         correlation_id: { type: :string },
                         error:          { type: :symbol }
                       }

            definition :handle_preference_query,
                       desc:    'Return the public default profile for an eligible peer.',
                       inputs:  {
                         requesting_agent_id: { type: :string, required: false }
                       },
                       outputs: {
                         success:             { type: :boolean },
                         profile:             { type: :hash },
                         responding_agent_id: { type: :string },
                         reason:              { type: :symbol },
                         error:               { type: :symbol }
                       }

            definition :handle_preference_response,
                       desc:    'Resolve a pending response from its expected peer once.',
                       inputs:  {
                         correlation_id:      { type: :string, required: true },
                         profile:             { type: :hash, required: true },
                         responding_agent_id: { type: :string, required: false }
                       },
                       outputs: {
                         success:  { type: :boolean },
                         resolved: { type: :boolean }
                       }

            definition :expire_pending_requests,
                       desc:    'Discard expired preference callbacks.',
                       inputs:  {},
                       outputs: {
                         success:         { type: :boolean },
                         expired:         { type: :integer },
                         correlation_ids: { type: :array }
                       }

            definition :dispatch_preference_message,
                       desc:    'Dispatch the existing preference exchange envelope.',
                       inputs:  {
                         type: { type: :string, required: false }
                       },
                       outputs: {
                         success:             { type: :boolean },
                         profile:             { type: :hash },
                         responding_agent_id: { type: :string },
                         reason:              { type: :symbol },
                         error:               { type: :string },
                         resolved:            { type: :boolean }
                       }
          end

          def query_preferences(target_agent_id:, domains: nil, callback: nil, ttl: nil, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            log.debug { "action=query_preferences target=#{target_agent_id} domains=#{domains.is_a?(Array) ? domains.size : 0} ttl=#{ttl}" }
            default_profile = Legion::Extensions::Mesh::Helpers::PreferenceProfile.default_profile

            client_name = settings[:client_name]
            unless transport_connected? && client_name.is_a?(String) && !client_name.strip.empty?
              log.debug 'action=query_preferences source=local_default reason=no_transport_or_client'
              return { success: true, source: :local_default, profile: default_profile }
            end

            correlation_id = SecureRandom.uuid
            cb = callback || default_preference_callback(target_agent_id: target_agent_id)
            pending = pending_requests(client_name: client_name)
            registered = pending.register(correlation_id: correlation_id, callback: cb, ttl: ttl, responder_id: target_agent_id)
            unless registered
              log.warn 'action=query_preferences source=local_default reason=registration_failed'
              return { success: true, source: :local_default, profile: default_profile, error: :query_failed }
            end

            publication = publish_preference_query(
              client_name:     client_name,
              target_agent_id: target_agent_id,
              correlation_id:  correlation_id,
              domains:         domains
            )

            accepted = publication.is_a?(Hash) && publication[:accepted] == true && publication[:status] == :accepted && pending.active?
            unless accepted
              log.warn 'action=query_preferences source=local_default reason=publication_not_accepted'
              return { success: true, source: :local_default, profile: default_profile, error: :query_failed }
            end

            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.info "action=query_preferences source=pending correlation_id=#{correlation_id} elapsed_ms=#{elapsed_ms}"
            { success: true, source: :pending, correlation_id: correlation_id, profile: default_profile }
          rescue IOError, SystemCallError, RuntimeError, Legion::Transport::EncryptionNotReady, Legion::Transport::PayloadTooLarge => e
            raise if e.is_a?(FrozenError)

            error = Legion::Extensions::Mesh::Helpers::PreferenceProfile.diagnostic(exception: e)
            handle_exception(error, level: :warn, operation: :query_preferences)
            { success: true, source: :local_default, profile: default_profile, error: :query_failed }
          ensure
            pending.cancel!(correlation_id: correlation_id) if pending && !accepted
          end

          def handle_preference_query(requesting_agent_id: nil, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            log.debug { "action=handle_preference_query requester=#{requesting_agent_id}" }
            client_name = settings[:client_name]
            if trust_available? && requesting_agent_id
              trust_result = check_requester_trust(requesting_agent_id)
              if trust_result == :denied
                log.debug 'action=handle_preference_query status=denied reason=insufficient_trust'
                return { success: false, reason: :insufficient_trust, responding_agent_id: client_name }
              end
            end

            # Trust between agents is not consent to publish a human's preferences.
            profile = Legion::Extensions::Mesh::Helpers::PreferenceProfile.default_profile

            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.info "action=handle_preference_query source=defaults elapsed_ms=#{elapsed_ms}"
            { success: true, profile: profile, responding_agent_id: client_name }
          rescue IOError, SystemCallError, RuntimeError => e
            raise if e.is_a?(FrozenError)

            error = Legion::Extensions::Mesh::Helpers::PreferenceProfile.diagnostic(exception: e)
            handle_exception(error, level: :warn, operation: :handle_preference_query)
            { success: false, error: :query_failed }
          end

          def handle_preference_response(correlation_id:, profile:, responding_agent_id: nil, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            log.debug { "action=handle_preference_response responder=#{responding_agent_id} correlation_id=#{correlation_id}" }
            unless Legion::Extensions::Mesh::Helpers::PreferenceProfile.peer_profile?(profile: profile)
              log.warn 'action=handle_preference_response status=rejected reason=invalid_profile'
              return { success: false, resolved: false }
            end

            public_profile = Legion::Extensions::Mesh::Helpers::PreferenceProfile.public_fields(profile: profile)
            resolved = pending_requests.resolve(correlation_id: correlation_id, result: public_profile, responder_id: responding_agent_id) do
              next unless responding_agent_id

              Legion::Extensions::Mesh::Helpers::PreferenceProfile.store_mesh_profile(
                agent_id:        responding_agent_id,
                profile:         public_profile,
                source_agent_id: responding_agent_id
              )
            end

            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.info "action=handle_preference_response resolved=#{resolved} elapsed_ms=#{elapsed_ms}"
            { success: resolved, resolved: resolved }
          end

          def expire_pending_requests(**)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            expired = pending_requests.expire
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.debug { "action=expire_pending_requests expired=#{expired.size} elapsed_ms=#{elapsed_ms}" }
            log.info "action=expire_pending_requests expired=#{expired.size} elapsed_ms=#{elapsed_ms}" unless expired.empty?
            { success: true, expired: expired.size, correlation_ids: expired }
          end

          def dispatch_preference_message(type: nil, **msg)
            log.debug { "action=dispatch_preference_message type=#{type}" }
            case type
            when 'preference_query'
              profile = handle_preference_query(**msg)
              publish_preference_response(msg, profile) if profile[:success]
              profile
            when 'preference_response'
              handle_preference_response(
                correlation_id:      msg[:correlation_id],
                profile:             msg[:profile] || {},
                responding_agent_id: msg[:responding_agent_id]
              )
            else
              log.warn "action=dispatch_preference_message status=rejected reason=unknown_type type=#{type}"
              { success: false, error: "unknown preference message type: #{type}" }
            end
          end

          private

          def pending_requests(client_name: settings[:client_name], **)
            Legion::Extensions::Mesh::Helpers::PendingRequests.hosted(client_name: client_name)
          end

          def publish_preference_response(msg, profile)
            client_name = profile[:responding_agent_id]
            unless transport_connected? && client_name.is_a?(String) && !client_name.strip.empty?
              log.debug 'action=publish_preference_response status=skipped reason=no_transport_or_client'
              return
            end

            result = Legion::Extensions::Mesh::Transport::Messages::PreferenceResponse.new(
              target_agent_id:     msg[:requesting_agent_id],
              responding_agent_id: client_name,
              profile:             profile[:profile],
              correlation_id:      msg[:correlation_id],
              spool:               false
            ).publish
            if result.is_a?(Hash) && result[:accepted] == false
              log.warn "action=publish_preference_response accepted=false status=#{result[:status]}"
            else
              log.debug 'action=publish_preference_response status=submitted'
            end
            result
          rescue IOError, SystemCallError, RuntimeError, Legion::Transport::EncryptionNotReady, Legion::Transport::PayloadTooLarge => e
            raise if e.is_a?(FrozenError)

            error = Legion::Extensions::Mesh::Helpers::PreferenceProfile.diagnostic(exception: e)
            handle_exception(error, level: :warn, operation: :publish_preference_response)
          end

          def publish_preference_query(client_name:, target_agent_id:, correlation_id:, domains:)
            Legion::Extensions::Mesh::Transport::Messages::PreferenceQuery.new(
              target_agent_id:     target_agent_id,
              requesting_agent_id: client_name,
              domains:             Legion::Extensions::Mesh::Helpers::PreferenceProfile.peer_domains(domains: domains),
              reply_to:            "agent.#{client_name}.preferences",
              correlation_id:      correlation_id,
              mandatory:           true,
              spool:               false
            ).publish
          end

          def default_preference_callback(target_agent_id:)
            lambda do |_profile|
              log.debug("[mesh] received and cached preferences for #{target_agent_id}")
            end
          end

          # Agent trust is supplied by the optional lex-agentic-social plugin.
          def trust_available?
            defined?(Legion::Extensions::Agentic::Social::Trust::Runners::Trust)
          end

          def check_requester_trust(agent_id)
            # Read the provider's shared trust map, including observations from previous calls.
            result = Legion::Extensions::Agentic::Social::Trust::Runners::Trust.get_trust(agent_id: agent_id, domain: :general)

            if !result.is_a?(Hash) || result[:error] || result[:success] == false
              :denied
            elsif result[:found] == false
              :allowed
            else
              composite = result[:trust][:composite] if result[:found] == true && result[:trust].is_a?(Hash)
              preferences = settings[:preferences]
              Legion::Extensions::Mesh::Helpers::Validation.validate_preferences!(preferences: preferences)
              composite.is_a?(Numeric) && composite.real? && composite.finite? && composite >= preferences[:trust_threshold] ? :allowed : :denied
            end
          rescue IOError, SystemCallError, RuntimeError => e
            raise if e.is_a?(FrozenError)

            error = Legion::Extensions::Mesh::Helpers::PreferenceProfile.diagnostic(exception: e)
            handle_exception(error, level: :warn, operation: :check_requester_trust)
            :denied
          end
        end
      end
    end
  end
end
