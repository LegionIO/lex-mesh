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

          def query_preferences(target_agent_id:, domains: nil, callback: nil, ttl: nil, **)
            default_profile = Legion::Extensions::Mesh::Helpers::PreferenceProfile.default_profile

            client_name = settings[:client_name]
            unless transport_connected? && client_name.is_a?(String) && !client_name.strip.empty?
              return { success: true, source: :local_default, profile: default_profile }
            end

            correlation_id = SecureRandom.uuid
            cb = callback || default_preference_callback(target_agent_id: target_agent_id)
            pending = pending_requests(client_name: client_name)
            registered = pending.register(correlation_id: correlation_id, callback: cb, ttl: ttl, responder_id: target_agent_id)
            return { success: true, source: :local_default, profile: default_profile, error: :query_failed } unless registered

            publication = publish_preference_query(
              client_name:     client_name,
              target_agent_id: target_agent_id,
              correlation_id:  correlation_id,
              domains:         domains
            )

            accepted = publication.is_a?(Hash) && publication[:accepted] == true && publication[:status] == :accepted && pending.active?
            return { success: true, source: :local_default, profile: default_profile, error: :query_failed } unless accepted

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
            client_name = settings[:client_name]
            if trust_available? && requesting_agent_id
              trust_result = check_requester_trust(requesting_agent_id)
              return { success: false, reason: :insufficient_trust, responding_agent_id: client_name } if trust_result == :denied
            end

            # Trust between agents is not consent to publish a human's preferences.
            profile = Legion::Extensions::Mesh::Helpers::PreferenceProfile.default_profile

            { success: true, profile: profile, responding_agent_id: client_name }
          rescue IOError, SystemCallError, RuntimeError => e
            raise if e.is_a?(FrozenError)

            error = Legion::Extensions::Mesh::Helpers::PreferenceProfile.diagnostic(exception: e)
            handle_exception(error, level: :warn, operation: :handle_preference_query)
            { success: false, error: :query_failed }
          end

          def handle_preference_response(correlation_id:, profile:, responding_agent_id: nil, **)
            return { resolved: false } unless Legion::Extensions::Mesh::Helpers::PreferenceProfile.peer_profile?(profile: profile)

            public_profile = Legion::Extensions::Mesh::Helpers::PreferenceProfile.public_fields(profile: profile)
            resolved = pending_requests.resolve(correlation_id: correlation_id, result: public_profile, responder_id: responding_agent_id) do
              next unless responding_agent_id

              Legion::Extensions::Mesh::Helpers::PreferenceProfile.store_mesh_profile(
                agent_id:        responding_agent_id,
                profile:         public_profile,
                source_agent_id: responding_agent_id
              )
            end

            { resolved: resolved }
          end

          def expire_pending_requests(**)
            expired = pending_requests.expire
            { expired: expired.size, correlation_ids: expired }
          end

          def dispatch_preference_message(type: nil, **msg)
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
              { success: false, error: "unknown preference message type: #{type}" }
            end
          end

          private

          def pending_requests(client_name: settings[:client_name], **)
            Legion::Extensions::Mesh::Helpers::PendingRequests.hosted(client_name: client_name)
          end

          def publish_preference_response(msg, profile)
            client_name = profile[:responding_agent_id]
            return unless transport_connected? && client_name.is_a?(String) && !client_name.strip.empty?

            Legion::Extensions::Mesh::Transport::Messages::PreferenceResponse.new(
              target_agent_id:     msg[:requesting_agent_id],
              responding_agent_id: client_name,
              profile:             profile[:profile],
              correlation_id:      msg[:correlation_id],
              spool:               false
            ).publish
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
