# frozen_string_literal: true

require 'securerandom'
require 'legion/extensions/mesh/helpers/pending_requests'
require 'legion/extensions/mesh/helpers/validation'
require 'legion/extensions/mesh/helpers/delegation'
require 'legion/extensions/mesh/helpers/registry'
require 'legion/extensions/mesh/runners/mesh'

module Legion
  module Extensions
    module Mesh
      module Runners
        module TaskRequest
          extend self
          include Legion::Extensions::Mesh::Runners::Mesh

          # Standalone clients have no host DSL; discovery supplies it when hosted.
          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :request_task,
                       desc:    'Record a pending request for a live local route; it does not execute a fleet job.',
                       inputs:  {
                         from:          { type: :string, required: true },
                         to:            { type: :string, required: true },
                         task:          { type: :string, required: true },
                         payload:       { type: :hash, required: true },
                         timeout:       { type: :number, required: false },
                         consent_level: { type: :symbol, required: false }
                       },
                       outputs: {
                         success:        { type: :boolean },
                         correlation_id: { type: :string },
                         delegation_id:  { type: :string },
                         target_agent:   { type: :string },
                         reason:         { type: :symbol },
                         requested:      { type: :string }
                       }

            definition :handle_task_reply,
                       desc:    'Resolve a pending local task callback once.',
                       inputs:  {
                         correlation_id: { type: :string, required: true },
                         result:         { type: :object, required: true }
                       },
                       outputs: {
                         success:        { type: :boolean },
                         resolved:       { type: :boolean },
                         correlation_id: { type: :string },
                         reason:         { type: :symbol }
                       }

            definition :pending_task_stats,
                       desc:    'Report the local pending task request count.',
                       inputs:  {},
                       outputs: {
                         success:       { type: :boolean },
                         pending_count: { type: :integer }
                       }

            definition :expire_pending_tasks,
                       desc:    'Discard expired local task requests.',
                       inputs:  {},
                       outputs: {
                         success:       { type: :boolean },
                         expired_count: { type: :integer },
                         expired_ids:   { type: :array }
                       }
          end

          def request_task(from:, to:, task:, payload:, timeout: nil, consent_level: :execute, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            log.debug { "action=request_task from=#{from} to=#{to} timeout=#{timeout} consent=#{consent_level}" }
            target_id = mesh_registry.task_target(to: to)
            unless target_id
              log.warn "action=request_task status=rejected reason=no_agent_found requested=#{to}"
              return { success: false, reason: :no_agent_found, requested: to }
            end

            # Avoid retaining a delegation for each request while routing is disabled.
            max_hops = settings[:routing][:max_hops]
            Legion::Extensions::Mesh::Helpers::Validation.validate_count!(value: max_hops, key: :max_hops)
            if max_hops.zero?
              log.debug 'action=request_task status=skipped reason=max_hops_exceeded'
              return { success: false, reason: :max_hops_exceeded }
            end

            timeout = settings[:task_request][:timeout] if timeout.nil?
            Legion::Extensions::Mesh::Helpers::Validation.validate_ttl!(value: timeout, key: :task_timeout)
            correlation_id = "task-#{SecureRandom.uuid}"

            delegation = delegation_tracker.create(
              from: from, to: target_id,
              task_context: task, consent_level: consent_level
            )
            if delegation[:error]
              log.warn "action=request_task status=rejected reason=#{delegation[:error]}"
              return { success: false, reason: delegation[:error] }
            end

            task_pending.register(
              correlation_id: correlation_id,
              callback:       nil,
              ttl:            timeout
            )

            # A live target can withdraw a capability after selection.
            capability = to unless target_id == to
            delivery = send_message(from: from, to: target_id, pattern: :unicast, capability: capability,
                                    payload: { type: :task_request, correlation_id: correlation_id,
                                               task: task, payload: payload, reply_to: from })
            return { success: false, reason: delivery[:error] } unless delivery[:sent]

            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.info "[mesh-task] request: from=#{from} to=#{target_id} task=#{task} cid=#{correlation_id[0..11]} elapsed_ms=#{elapsed_ms}"
            { success: true, correlation_id: correlation_id, delegation_id: delegation[:delegation_id],
              target_agent: target_id }
          ensure
            if delegation && delegation[:delegation_id] && !delivery&.[](:sent)
              task_pending.cancel!(correlation_id: correlation_id)
              delegation_tracker.revoke(delegation[:delegation_id])
              log.warn "action=request_task status=cancelled delegation_id=#{delegation[:delegation_id]} reason=#{delivery&.dig(:error) || :delivery_failed}"
            end
          end

          def handle_task_reply(correlation_id:, result:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            resolved = task_pending.resolve(correlation_id: correlation_id, result: result)
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            if resolved
              log.debug "[mesh-task] reply resolved: cid=#{correlation_id[0..11]}"
              log.info "action=handle_task_reply resolved=true elapsed_ms=#{elapsed_ms}"
              { success: true, resolved: true, correlation_id: correlation_id }
            else
              log.debug { "action=handle_task_reply resolved=false reason=not_found elapsed_ms=#{elapsed_ms}" }
              { success: false, reason: :not_found, correlation_id: correlation_id }
            end
          end

          def pending_task_stats(**)
            count = task_pending.pending_count
            log.debug { "action=pending_task_stats pending=#{count}" }
            { success: true, pending_count: count }
          end

          def expire_pending_tasks(**)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            expired = task_pending.expire
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.debug "[mesh-task] expired #{expired.size} pending tasks" unless expired.empty?
            log.info "action=expire_pending_tasks expired=#{expired.size} elapsed_ms=#{elapsed_ms}" unless expired.empty?
            { success: true, expired_count: expired.size, expired_ids: expired }
          end

          private

          def task_pending
            @task_pending ||= Legion::Extensions::Mesh::Helpers::PendingRequests.new
          end

          def delegation_tracker
            @delegation_tracker ||= Legion::Extensions::Mesh::Helpers::Delegation.new
          end
        end
      end
    end
  end
end
