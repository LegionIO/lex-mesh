# frozen_string_literal: true

require 'legion/logging'
require 'legion/transport'
require 'legion/extensions/mesh/helpers/delegation'

module Legion
  module Extensions
    module Mesh
      module Runners
        module Delegation
          extend self
          include Legion::Logging::Helper

          # Standalone clients have no host DSL; discovery supplies it when hosted.
          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :delegate,
                       desc:    'Record a bounded delegation and attempt its audit event.',
                       inputs:  {
                         from:                 { type: :string, required: true },
                         to:                   { type: :string, required: true },
                         task_context:         { type: :object, required: true },
                         consent_level:        { type: :symbol, required: false },
                         parent_delegation_id: { type: :string, required: false }
                       },
                       outputs: {
                         success:       { type: :boolean },
                         delegation_id: { type: :string },
                         depth:         { type: :integer },
                         error:         { type: :symbol }
                       }

            definition :complete_delegation,
                       desc:    'Complete an active local delegation.',
                       inputs:  {
                         delegation_id: { type: :string, required: true }
                       },
                       outputs: {
                         success:       { type: :boolean },
                         delegation_id: { type: :string },
                         reason:        { type: :symbol }
                       }

            definition :revoke_delegation,
                       desc:    'Revoke an active local delegation.',
                       inputs:  {
                         delegation_id: { type: :string, required: true }
                       },
                       outputs: {
                         success:       { type: :boolean },
                         delegation_id: { type: :string },
                         reason:        { type: :symbol }
                       }

            definition :delegation_chain,
                       desc:    'Read the retained delegation ancestry.',
                       inputs:  {
                         delegation_id: { type: :string, required: true }
                       },
                       outputs: {
                         success: { type: :boolean },
                         chain:   { type: :array },
                         depth:   { type: :integer }
                       }

            definition :agent_delegations,
                       desc:    'Read an agent delegation list with an optional status filter.',
                       inputs:  {
                         agent_id: { type: :string, required: true },
                         status:   { type: :symbol, required: false }
                       },
                       outputs: {
                         success:     { type: :boolean },
                         delegations: { type: :array },
                         count:       { type: :integer }
                       }

            definition :delegation_stats,
                       desc:    'Report retained delegation counts.',
                       inputs:  {},
                       outputs: {
                         success:   { type: :boolean },
                         total:     { type: :integer },
                         active:    { type: :integer },
                         avg_depth: { type: :number },
                         max_depth: { type: :integer }
                       }
          end

          def delegate(from:, to:, task_context:, consent_level: :execute, parent_delegation_id: nil, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            log.debug { "action=delegate from=#{from} to=#{to} consent=#{consent_level} parent=#{!parent_delegation_id.nil?}" }
            result = delegation_tracker.create(
              from:                 from,
              to:                   to,
              task_context:         task_context,
              consent_level:        consent_level.to_sym,
              parent_delegation_id: parent_delegation_id
            )
            if result[:error]
              log.warn "action=delegate status=rejected reason=#{result[:error]}"
              return { success: false, **result }
            end

            publish_delegation_event('delegation.created', result)
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.info "action=delegate status=created delegation_id=#{result[:delegation_id]} depth=#{result[:depth]} elapsed_ms=#{elapsed_ms}"
            { success: true, delegation_id: result[:delegation_id], depth: result[:depth] }
          end

          def complete_delegation(delegation_id:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            log.debug { "action=complete_delegation delegation_id=#{delegation_id}" }
            result = delegation_tracker.complete(delegation_id)
            unless result
              log.debug 'action=complete_delegation status=skipped reason=not_found_or_inactive'
              return { success: false, reason: :not_found_or_inactive }
            end

            publish_delegation_event('delegation.completed', result)
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.info "action=complete_delegation delegation_id=#{delegation_id} status=completed elapsed_ms=#{elapsed_ms}"
            { success: true, delegation_id: delegation_id }
          end

          def revoke_delegation(delegation_id:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            log.debug { "action=revoke_delegation delegation_id=#{delegation_id}" }
            result = delegation_tracker.revoke(delegation_id)
            unless result
              log.debug 'action=revoke_delegation status=skipped reason=not_found_or_inactive'
              return { success: false, reason: :not_found_or_inactive }
            end

            publish_delegation_event('delegation.revoked', result)
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.info "action=revoke_delegation delegation_id=#{delegation_id} status=revoked elapsed_ms=#{elapsed_ms}"
            { success: true, delegation_id: delegation_id }
          end

          def delegation_chain(delegation_id:, **)
            chain = delegation_tracker.chain(delegation_id)
            log.debug { "action=delegation_chain delegation_id=#{delegation_id} count=#{chain.size}" }
            { success: true, chain: chain, depth: [chain.size - 1, 0].max }
          end

          def agent_delegations(agent_id:, status: nil, **)
            results = delegation_tracker.for_agent(agent_id, status: status&.to_sym)
            log.debug { "action=agent_delegations agent=#{agent_id} status=#{status} count=#{results.size}" }
            { success: true, delegations: results, count: results.size }
          end

          def delegation_stats(**)
            stats = delegation_tracker.stats
            log.debug { "action=delegation_stats total=#{stats[:total]} active=#{stats[:active]} max_depth=#{stats[:max_depth]}" }
            stats.merge(success: true)
          end

          private

          def publish_delegation_event(event_type, record)
            # Audit events are supported only when the optional lex-audit plugin is loaded.
            return unless defined?(Legion::Extensions::Audit::Transport::Messages::Audit)

            Legion::Extensions::Audit::Transport::Messages::Audit.new(
              event_type:   event_type,
              principal_id: record[:from_agent_id],
              action:       event_type.split('.').last,
              resource:     "delegation:#{record[:delegation_id]}",
              detail:       { to: record[:to_agent_id], depth: record[:depth], consent: record[:consent_level] }
            ).publish
          rescue IOError, SystemCallError, Timeout::Error, Legion::Transport::EncryptionNotReady, Legion::Transport::PayloadTooLarge => e
            handle_exception(e, level: :warn, operation: :publish_delegation_event)
          end

          def delegation_tracker
            @delegation_tracker ||= Legion::Extensions::Mesh::Helpers::Delegation.new
          end
        end
      end
    end
  end
end
