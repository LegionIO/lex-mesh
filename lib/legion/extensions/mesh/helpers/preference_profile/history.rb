# frozen_string_literal: true

require 'digest'
require 'time'
require 'legion/json'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/mesh/helpers/validation'

module Legion
  module Extensions
    module Mesh
      module Helpers
        module PreferenceProfile
          # Keep the memory provider as the single source of truth. A revision makes
          # same-clock updates deterministic even when a restored store changes row order.
          class History
            include Legion::Settings::Helper
            include Legion::Logging::Helper
            include Legion::JSON::Helper

            @write_lock = Mutex.new
            LEGACY = /\A\{\s*(?::domain\s*=>|domain:)\s*"(\w+)",\s*(?::value\s*=>|value:)\s*"(\w+)",\s*(?::source\s*=>|source:)\s*"(\w+)"\s*\}\z/

            class << self
              include Legion::Logging::Helper
              include Legion::JSON::Helper

              # A revision check and append must remain atomic across all History instances.
              def synchronize_write(**, &)
                write_lock.synchronize(&)
              end

              def parse(trace:, owner_id: nil, agent_id: nil, **)
                return unless trace.is_a?(Hash)
                return if trace[:revoked] || trace[:status].to_s == 'revoked' || trace[:storage_tier].to_s == 'erased'

                data = payload(trace[:content_payload])
                return unless data && valid_payload?(data, owner_id, agent_id)

                item = Legion::Extensions::Mesh::Helpers::PreferenceProfile.normalize_preference(
                  domain: data[:domain], value: data[:value], source: data[:source]
                )
                return unless item
                return if Array(trace[:domain_tags]).any? { |tag| tag.to_s.start_with?('preference:') && tag.to_s != "preference:#{item[:domain]}" }

                confidence = trace.fetch(:confidence, item[:confidence])
                return unless valid_confidence?(confidence)

                item.merge(confidence: confidence, revision: data.fetch(:revision, 0), evidence_digest: data[:evidence_digest])
              end

              private

              attr_reader :write_lock

              def valid_confidence?(confidence)
                confidence.is_a?(Numeric) && confidence.real? && confidence.finite? && confidence.between?(0, 1)
              end

              def payload(value)
                if value.is_a?(String)
                  return if value.bytesize > 4096 || !value.valid_encoding?
                  if (match = LEGACY.match(value))
                    return { domain: match[1], value: match[2], source: match[3] }
                  end
                  return unless value.strip.start_with?('{')

                  value = json_load(value)
                end
                return unless value.is_a?(Hash)

                # Legacy stores may have returned a hash with string keys.
                return unless value.keys.all? { |key| key.is_a?(Symbol) || (key.is_a?(String) && key.ascii_only? && key.bytesize <= 64) }

                data = value.transform_keys(&:to_sym)
                data if data.size == value.size
              rescue Legion::JSON::ParseError => e
                error = Legion::Extensions::Mesh::Helpers::PreferenceProfile.diagnostic(exception: e)
                handle_exception(error, level: :warn, operation: :parse_preference)
                nil
              end

              def valid_payload?(data, owner_id, agent_id)
                return false if data[:revoked] || data[:status].to_s == 'revoked'
                return false if data[:conversation_id] || data[:project_id] || data[:scope]
                return false unless matches_scope?(data, owner_id, agent_id)
                return false if data.key?(:evidence_digest) && !data[:evidence_digest].to_s.match?(/\A[a-f0-9]{64}\z/)

                revision = data.fetch(:revision, 0)
                revision.is_a?(Integer) && revision >= 0
              end

              def matches_scope?(data, owner_id, agent_id)
                return false if owner_id && %i[owner_id identity principal_id].any? { |key| data.key?(key) && data[key].to_s != owner_id }

                !agent_id || !data.key?(:agent_id) || data[:agent_id].to_s == agent_id
              end
            end

            def initialize(owner_id:, agent_id:, runner:, **)
              @owner_id = owner_id
              @agent_id = agent_id
              @runner = runner
            end

            def effective(**)
              reason = unavailable_reason(:retrieve_by_domain)
              reason = :identity_blocked if !reason && Legion::Extensions::Mesh::Helpers::PreferenceProfile.blocked?(owner_id: @owner_id)
              if reason
                log.debug { "action=resolve_preferences status=skipped reason=#{reason}" }
                return []
              end

              entries, failure = read
              if failure
                log.warn "action=resolve_preferences status=failed reason=#{failure}"
                return []
              end

              log.debug { "action=resolve_preferences entries=#{entries.size}" }

              candidates(entries).group_by { |item| item[:domain] }.sort.map do |_domain, options|
                selected = latest(options)
                selected.slice(:id, :domain, :value, :source, :confidence, :evidence_digest).compact.merge(identity: @owner_id, content: selected[:value])
              end
            rescue IOError, SystemCallError, RuntimeError => e
              raise if e.is_a?(FrozenError)

              error = Legion::Extensions::Mesh::Helpers::PreferenceProfile.diagnostic(exception: e)
              handle_exception(error, level: :warn, operation: :resolve_preferences)
              []
            end

            def store(preference:, evidence_id: nil, **)
              reason = unavailable_reason(:retrieve_by_domain, :store_trace)
              return { stored: false, reason: reason } if reason

              digest = Digest::SHA256.hexdigest(evidence_id.to_s) unless evidence_id.to_s.strip.empty?
              return { stored: false, reason: :missing_evidence } if preference[:source] == 'observation' && !digest

              self.class.synchronize_write do
                return { stored: false, reason: :identity_blocked } if Legion::Extensions::Mesh::Helpers::PreferenceProfile.blocked?(owner_id: @owner_id)

                entries, failure = read
                return { stored: false, reason: failure } if failure

                prior = candidates(entries).select { |item| item[:domain] == preference[:domain] && item[:source] == preference[:source] }
                write_change(preference, prior, digest)
              end
            rescue IOError, SystemCallError, RuntimeError => e
              raise if e.is_a?(FrozenError)

              error = Legion::Extensions::Mesh::Helpers::PreferenceProfile.diagnostic(exception: e)
              handle_exception(error, level: :warn, operation: :store_preference)
              { stored: false, reason: :write_failed }
            end

            def clear!(source: nil, **)
              reason = unavailable_reason(:retrieve_by_domain, :delete_trace)
              return { cleared: false, reason: reason } if reason

              # Erasure never depends on the deployment's scoring weights.
              sources = Legion::Extensions::Mesh::PREFERENCE_SOURCES
              return { cleared: false, reason: :invalid_source } unless source.nil? || sources.any? { |key| key.to_s == source.to_s }

              self.class.synchronize_write do
                entries, failure = read
                return { cleared: false, reason: failure } if failure

                ids = entries.filter_map do |trace|
                  next if source && parse(trace)&.dig(:source) != source.to_s

                  trace[:trace_id]
                end.uniq
                count = ids.count do |id|
                  result = @runner.delete_trace(trace_id: id, identity: @owner_id, agent_id: @agent_id)
                  deletion_confirmed?(result: result, trace_id: id)
                end
                return { cleared: false, reason: :delete_failed, count: count } unless count == ids.size

                { cleared: true, owner_id: @owner_id, source: source, count: count }
              end
            rescue IOError, SystemCallError, RuntimeError => e
              raise if e.is_a?(FrozenError)

              error = Legion::Extensions::Mesh::Helpers::PreferenceProfile.diagnostic(exception: e)
              handle_exception(error, level: :warn, operation: :clear_preferences)
              { cleared: false, reason: :delete_failed }
            end

            private

            # lex-agentic-memory 0.2.3 and injected providers must declare both
            # scope keys. Legacy providers accept ** and can use a shared backend.
            def unavailable_reason(*methods)
              return :memory_not_available unless @runner
              return :missing_scope unless Legion::Extensions::Mesh::Helpers::PreferenceProfile.valid_scope?(agent_id: @agent_id, owner_id: @owner_id)

              methods.each do |name|
                return :scoped_memory_unavailable unless @runner.respond_to?(name)

                keys = @runner.public_method(name).parameters.filter_map { |kind, key| key if %i[key keyreq].include?(kind) }
                return :scoped_memory_unavailable unless keys.include?(:agent_id) && keys.include?(:identity)
              end
              nil
            end

            def read
              result = @runner.retrieve_by_domain(domain_tag: 'preference', limit: nil, agent_id: @agent_id, identity: @owner_id)
              return [[], :read_failed] unless result.is_a?(Hash)
              return [[], result[:reason] || :read_failed] if result[:success] == false || result[:error] || !result[:traces].is_a?(Array)

              [result[:traces].select { |trace| owned?(trace) }, nil]
            end

            def deletion_confirmed?(result:, trace_id:)
              result.is_a?(Hash) && result[:deleted] == true && result[:success] != false && result.fetch(:trace_id, trace_id) == trace_id
            end

            def owned?(trace)
              return false unless trace.is_a?(Hash) && !trace[:trace_id].to_s.strip.empty?
              return false unless trace[:partition_id].to_s == @agent_id && trace[:trace_type].to_s == 'semantic'
              return false if %i[agent_id owner_id identity].any? { |key| trace.key?(key) && trace[key].to_s != (key == :agent_id ? @agent_id : @owner_id) }

              tags = Array(trace[:domain_tags]).map(&:to_s)
              return false unless tags.include?('preference') && tags.include?("owner:#{@owner_id}")

              tags.all? { |tag| !tag.match?(/\A(?:partner|owner):/i) || ["owner:#{@owner_id}", "partner:#{@owner_id}"].include?(tag) }
            end

            def parse(trace)
              self.class.parse(trace: trace, owner_id: @owner_id, agent_id: @agent_id)
            end

            def candidates(entries)
              entries.filter_map do |trace|
                next if trace[:origin].to_s == 'mesh_transfer'

                item = parse(trace)
                next unless item
                # Legacy observation rows were generated solely from channel usage.
                next if item[:source] == 'observation' && !item[:evidence_digest]

                item.merge(id: trace[:trace_id].to_s, created_at: created_at(trace[:created_at]))
              end
            end

            def created_at(value)
              return value.to_r if value.is_a?(Time)
              return 0 unless value.is_a?(String)

              Time.iso8601(value).to_r
            rescue ArgumentError => e
              error = Legion::Extensions::Mesh::Helpers::PreferenceProfile.diagnostic(exception: e)
              handle_exception(error, level: :warn, operation: :read_preference_timestamp)
              0
            end

            def latest(options)
              weights = settings[:preferences][:source_confidence]
              options.max_by do |item|
                [weights[item[:source].to_sym], item[:revision], item[:created_at], item[:id]]
              end
            end

            def write_change(preference, prior, digest)
              previous = latest(prior)
              replay = prior.find { |item| item[:evidence_digest] == digest } if digest
              return { stored: false, reason: :conflicting_evidence } if replay && replay[:value] != preference[:value]

              if replay || previous&.dig(:value) == preference[:value]
                return preference.merge(stored: true, duplicate: true, trace_id: (replay || previous)[:id])
              end

              append(preference, previous ? previous[:revision] + 1 : 1, digest)
            end

            def append(preference, revision, digest)
              payload = preference.slice(:domain, :value, :source).merge(revision: revision, evidence_digest: digest).compact
              result = @runner.store_trace(
                type: :semantic, content_payload: json_dump(payload),
                domain_tags: ['preference', "preference:#{preference[:domain]}", "owner:#{@owner_id}"],
                origin: :direct_experience, confidence: preference[:confidence], identity: @owner_id, agent_id: @agent_id
              )
              return { stored: false, reason: :write_failed } unless result.is_a?(Hash)
              if result[:success] == false || result[:error] || result[:stored] == false || result[:durable] == false || result[:trace_id].to_s.strip.empty?
                return { stored: false, reason: result[:reason] || :write_failed }
              end

              preference.merge(stored: true, trace_id: result[:trace_id])
            end
          end
        end
      end
    end
  end
end
