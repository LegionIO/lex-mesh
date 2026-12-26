# frozen_string_literal: true

require 'concurrent/hash'
require 'digest/sha2'
require 'securerandom'
require 'legion/cache'
require 'legion/json'
require 'legion/json/helper'
require 'legion/logging'
require 'legion/extensions/mesh/helpers/validation'
require 'legion/extensions/mesh/helpers/preference_profile/history'
require 'legion/extensions/mesh/helpers/preference_profile/turn'

module Legion
  module Extensions
    module Mesh
      module Helpers
        module PreferenceProfile
          VALID_VALUES = {
            'verbosity'       => %i[terse concise normal detailed verbose].freeze,
            'tone'            => %i[casual conversational professional formal].freeze,
            'format'          => %i[plain structured markdown].freeze,
            'technical_depth' => %i[high_level moderate deep implementation].freeze
          }.freeze

          INSTRUCTION_MAP = {
            verbosity:       {
              terse:    'Keep responses extremely short — one or two sentences max.',
              concise:  'Keep responses brief and to the point.',
              normal:   'Use a moderate response length with enough context to explain the answer.',
              detailed: 'Provide thorough, detailed responses.',
              verbose:  'Be comprehensive and expansive in your responses.'
            }.freeze,
            tone:            {
              casual:         'Use casual, friendly language.',
              conversational: 'Use a warm, conversational tone.',
              professional:   'Use a clear, professional tone.',
              formal:         'Use formal, professional language.'
            }.freeze,
            format:          {
              plain:      'Use plain text without formatting.',
              structured: 'Organize the response into clear bullet points.',
              markdown:   'Use rich markdown formatting with headers and code blocks.'
            }.freeze,
            technical_depth: {
              high_level:     'Keep explanations high-level, avoid implementation details.',
              moderate:       'Explain the key technical details at a moderate depth.',
              deep:           'Include technical depth and implementation details.',
              implementation: 'Include implementation details, code examples, and edge cases.'
            }.freeze
          }.freeze

          PEER_FIELDS = %w[verbosity tone format technical_depth personality custom sources resolved_at].freeze
          INDIRECT = %i[quoted forwarded attachment document generated incognito internal replay replayed tool_call_id tool_result
                        instructions system_prompt partner_context_items].freeze
          @state_lock = Mutex.new
          @observations = Concurrent::Hash.new
          @event_windows = Concurrent::Hash.new
          @peer_responses = Concurrent::Hash.new

          class << self
            include Legion::Cache::Helper
            include Legion::JSON::Helper
            include Legion::Settings::Helper

            # Parsing and storage errors may carry private documents and nested causes.
            # Keep only the error category and the local rescue site for logging.
            def diagnostic(exception:, **)
              error = case exception
                      when Legion::JSON::ParseError then Legion::JSON::ParseError.new('Malformed preference data')
                      when ArgumentError then ArgumentError.new('Invalid preference timestamp')
                      when IOError then IOError.new('Preference I/O failed')
                      when SystemCallError then SystemCallError.new('Preference system call failed', exception.errno)
                      else RuntimeError.new('Preference operation failed')
                      end
              frame = caller_locations(1, 1).first
              error.set_backtrace(["#{File.basename(frame.path)}:#{frame.lineno}:in '#{frame.base_label}'"])
              error
            end

            # Only these typed values can become durable communication preferences.
            # Caller-provided prose and agent-to-agent profiles never enter this path.
            def normalize_preference(domain:, value:, source: 'explicit', **)
              return unless [domain, value, source].all? { |item| (item.is_a?(String) || item.is_a?(Symbol)) && item.to_s.ascii_only? }

              domain = domain.to_s.strip.downcase
              value = value.to_s.strip.downcase
              source = source.to_s
              return unless VALID_VALUES[domain]&.any? { |item| item.to_s == value }

              source_key = Legion::Extensions::Mesh::PREFERENCE_SOURCES.find { |key| key.to_s == source }
              return unless source_key

              preferences = settings[:preferences]
              Legion::Extensions::Mesh::Helpers::Validation.validate_preferences!(preferences: preferences)
              { domain: domain, value: value, source: source, confidence: preferences[:source_confidence][source_key] }
            end

            def default_profile(**)
              preferences = settings[:preferences]
              Legion::Extensions::Mesh::Helpers::Validation.validate_preferences!(preferences: preferences)
              typed_defaults(values: preferences[:defaults]).merge(personality: nil, custom: {}, sources: [:defaults], resolved_at: Time.now)
            end

            # The host has already restricted these inputs to the current human,
            # agent, project and task. This projection never reads or writes memory.
            def for_turn(seeds: [], entries: [], recall: [], owner_id: nil, **)
              Legion::Extensions::Mesh::Helpers::PreferenceProfile::Turn.resolve(
                seeds: seeds, entries: entries, recall: recall, owner_id: owner_id
              )
            end

            def resolve(owner_id:, overrides: nil, personality: nil, agent_id: nil, runner: nil, **)
              agent_id = local_agent_id(agent_id)
              profile = default_profile.merge(personality: personality, private: true)
              stored = effective_preferences(owner_id: owner_id, agent_id: agent_id, runner: runner)
              winners = stored.to_h { |item| [item[:domain], item] }
              apply_overrides!(profile: profile, winners: winners, overrides: overrides, owner_id: owner_id, agent_id: agent_id)

              winners.each_value do |item|
                domain = item[:domain].to_sym
                profile[domain] = item[:value].to_sym
                (profile[:explicit_domains] ||= []) << domain if item[:source] == 'explicit'
                profile[:sources] << item[:source].to_sym
              end
              profile[:sources].uniq!
              profile
            end

            def effective_preferences(owner_id:, agent_id: nil, runner: nil, **)
              started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              log.debug { "action=effective_preferences runner_supplied=#{!runner.nil?}" }
              selected = history_for(owner_id: owner_id, agent_id: agent_id, runner: runner).effective
              elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
              log.info "action=effective_preferences selected=#{selected.size} elapsed_ms=#{elapsed_ms}"
              selected
            end

            def fetch_preference_traces(owner_id:, agent_id: nil, runner: nil, **)
              effective_preferences(owner_id: owner_id, agent_id: agent_id, runner: runner)
            end

            # Published GAIA partner models pass the trace positionally.
            def parse_preference_trace(record = nil, trace: record, **)
              Legion::Extensions::Mesh::Helpers::PreferenceProfile::History.parse(trace: trace)&.slice(:domain, :value, :source, :confidence)
            end

            def store_preference(owner_id:, domain:, value:, source: 'explicit', agent_id: nil, runner: nil, evidence_id: nil, **context)
              agent_id = local_agent_id(agent_id)
              started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              unless owner_default?(context, owner_id.to_s, agent_id)
                log.warn 'action=store_preference status=rejected reason=invalid_scope'
                return { stored: false, reason: :invalid_scope }
              end

              preference = normalize_preference(domain: domain, value: value, source: source)
              unless preference
                log.warn 'action=store_preference status=rejected reason=invalid_preference'
                return { stored: false, reason: :invalid_preference }
              end

              log.debug { "action=store_preference domain=#{preference[:domain]} source=#{preference[:source]} evidence=#{!evidence_id.nil?}" }
              result = history_for(owner_id: owner_id, agent_id: agent_id, runner: runner).store(preference: preference, evidence_id: evidence_id)
              elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
              if result[:stored]
                log.info "action=store_preference stored=true duplicate=#{result[:duplicate] == true} elapsed_ms=#{elapsed_ms}"
              else
                log.warn "action=store_preference stored=false reason=#{result[:reason]} elapsed_ms=#{elapsed_ms}"
              end
              result
            end

            def clear_preferences!(owner_id:, source: nil, agent_id: nil, runner: nil, **)
              started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              log.debug { "action=clear_preferences source_filter=#{!source.nil?}" }
              result = history_for(owner_id: owner_id, agent_id: agent_id, runner: runner).clear!(source: source)
              elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
              if result[:cleared]
                log.info "action=clear_preferences cleared=true count=#{result[:count]} elapsed_ms=#{elapsed_ms}"
              else
                log.warn "action=clear_preferences cleared=false reason=#{result[:reason]} count=#{result[:count] || 0} elapsed_ms=#{elapsed_ms}"
              end
              result
            end

            alias clear_preferences clear_preferences!

            def erase_partner!(identity:, agent_id: nil, runner: nil, **)
              owner_id = identity.to_s
              agent_id = local_agent_id(agent_id)
              result = clear_preferences!(owner_id: owner_id, agent_id: agent_id, runner: runner)
              @state_lock.synchronize do
                @observations.delete([agent_id, owner_id])
                @event_windows.delete(event_scope(agent_id, owner_id))
              end
              clear_mesh_cache!(agent_id: owner_id)
              log.info "action=erase_partner local_cleared=true history_cleared=#{result[:cleared]} traces_deleted=#{result[:count] || 0}"
              { erased: result[:cleared], identity: owner_id, traces_deleted: result[:count] || 0, reason: result[:reason] }.compact
            end

            def preference_instructions(profile:, **)
              defaults = typed_defaults(values: settings[:preferences][:defaults])
              explicit = Array(profile[:explicit_domains])
              lines = INSTRUCTION_MAP.filter_map do |domain, value_map|
                current = profile[domain]
                value_map[current] if current != defaults[domain] || explicit.include?(domain)
              end

              lines.join(' ') unless lines.empty?
            end

            # Only public, validated replies enter the local tier. The bounded
            # response index keeps standalone clients usable without a cache driver.
            def store_mesh_profile(agent_id:, profile:, source_agent_id:, **)
              key = agent_id.to_s
              return { stored: false, reason: :identity_mismatch } if key.strip.empty? || key != source_agent_id.to_s
              return { stored: false, reason: :invalid_profile } unless peer_profile?(profile: profile)

              fields = public_fields(profile: profile)
              preferences = settings[:preferences]
              Legion::Extensions::Mesh::Helpers::Validation.validate_preferences!(preferences: preferences)
              @state_lock.synchronize do
                discard_reply(@peer_responses, key)
                trim_replies(@peer_responses, preferences[:max_tracked_owners] - 1)

                reference = ":peer:#{SecureRandom.uuid}"
                entry = { received_at: Time.now, ttl: [preferences[:cache_ttl], preferences[:lookup_ttl]].min }
                if local_cache_connected? && local_cache_set(reference, fields, ttl: preferences[:cache_ttl])
                  entry[:reference] = reference
                else
                  entry[:profile] = fields
                end
                @peer_responses[key] = entry
              end
              { stored: true, agent_id: key, origin: :mesh_transfer }
            end

            def cached_mesh_profile(agent_id:, ttl: nil, **)
              key = agent_id.to_s
              preferences = settings[:preferences]
              Legion::Extensions::Mesh::Helpers::Validation.validate_preferences!(preferences: preferences)
              @state_lock.synchronize do
                trim_replies(@peer_responses, preferences[:max_tracked_owners])
                entry = @peer_responses[key]
                next unless entry

                # A longer policy after reload must never revive an old response.
                age_limit = [entry[:ttl], preferences[:lookup_ttl], preferences[:cache_ttl], ttl].compact.min
                if Time.now - entry[:received_at] >= age_limit
                  discard_reply(@peer_responses, key)
                  next
                end

                fields = entry[:profile]
                fields = local_cache_get(entry[:reference]) if entry[:reference] && local_cache_connected?
                public_fields(profile: fields) if fields
              end
            end

            def clear_mesh_cache!(agent_id: nil, **)
              @state_lock.synchronize do
                keys = agent_id ? [agent_id.to_s] : @peer_responses.keys
                keys.each { |key| discard_reply(@peer_responses, key) }
              end
              nil
            end

            alias clear_mesh_cache clear_mesh_cache!

            def for_agent(agent_id:, ttl: nil, **)
              cached = cached_mesh_profile(agent_id: agent_id, ttl: ttl)
              { source: cached ? :mesh_cache : :local, agent_id: agent_id, profile: cached || default_profile,
                compatibility: compute_compatibility(profile: cached) }
            end

            def peer_profile?(profile:, **)
              return false unless profile.is_a?(Hash) && profile.size <= PEER_FIELDS.size

              keys = profile.keys.map(&:to_s)
              return false unless keys.uniq == keys && (keys - PEER_FIELDS).empty?
              return true unless keys.include?('sources')

              sources = profile[:sources] || profile['sources']
              sources.is_a?(Array) && sources.size == 1 && sources.first.to_s == 'defaults'
            end

            def peer_domains(domains:, **)
              return [] unless domains.is_a?(Array)

              allowed = VALID_VALUES.keys + ['personality']
              preferences = settings[:preferences]
              Legion::Extensions::Mesh::Helpers::Validation.validate_preferences!(preferences: preferences)
              limit = preferences[:max_query_domains]
              domains.first(limit).filter_map do |domain|
                next unless domain.is_a?(String) || domain.is_a?(Symbol)

                domain.to_sym if allowed.include?(domain.to_s)
              end.uniq
            end

            def public_fields(profile:, **)
              return {} unless peer_profile?(profile: profile)

              public_profile = {}
              VALID_VALUES.each do |domain, values|
                value = profile[domain.to_sym] || profile[domain]
                match = values.find { |candidate| candidate.to_s == value.to_s }
                public_profile[domain.to_sym] = match if match
              end
              traits = profile[:personality] || profile['personality']
              if traits.is_a?(Hash)
                public_profile[:personality] = %i[openness conscientiousness extraversion agreeableness neuroticism].filter_map do |name|
                  value = traits[name] || traits[name.to_s]
                  [name, value] if value.is_a?(Numeric) && value.real? && value.finite? && value.between?(0, 1)
                end.to_h
              end
              public_profile
            end

            def compute_compatibility(profile:, **)
              return unless profile.is_a?(Hash) && profile[:personality].is_a?(Hash) && profile[:personality].any?

              # Only installations running the optional lex-agentic-self plugin can compare traits.
              return unless defined?(Legion::Extensions::Agentic::Self::Personality::Runners::Personality)

              runner = Legion::Extensions::Agentic::Self::Personality::Runners::Personality
              result = runner.personality_compatibility(other_profile: profile[:personality])
              { score: result[:compatibility], interpretation: result[:interpretation] }
            rescue IOError, SystemCallError, RuntimeError => e
              raise if e.is_a?(FrozenError)

              error = diagnostic(exception: e)
              handle_exception(error, level: :warn, operation: :mesh_preference_compatibility)
              nil
            end

            # No message content or channel statistics are retained. A positive observation count
            # means contact only. The caller must supply a separately identified, typed preference.
            def update_from_observation(owner_id:, signals:, agent_id: nil, runner: nil, **)
              agent_id = local_agent_id(agent_id)
              identity = owner_id.to_s
              started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              log.debug 'action=update_from_observation status=checking_scope'
              reason = if !valid_scope?(agent_id: agent_id, owner_id: identity)
                         :missing_scope
                       elsif blocked?(owner_id: identity)
                         :identity_blocked
                       elsif !observation_matches?(signals, identity, agent_id)
                         :identity_mismatch
                       end
              if reason
                log.debug { "action=update_from_observation status=skipped reason=#{reason}" }
                return { updated: false, reason: reason }
              end

              evidence_id = signals[:observed_exchange_id] || signals[:feedback_id] || signals[:exchange_id]
              new_event = count_observation(agent_id, identity, evidence_id)
              preference = signals[:preference]
              elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
              log.info "action=update_from_observation new_event=#{new_event} preference_present=#{!preference.nil?} elapsed_ms=#{elapsed_ms}"
              return { updated: new_event } if preference.nil?
              return { updated: false, reason: :duplicate } unless new_event

              unless preference.is_a?(Hash) && owner_default?(preference, identity, agent_id)
                log.warn 'action=update_from_observation status=rejected reason=invalid_scope'
                return { updated: false, reason: :invalid_scope }
              end

              result = store_preference(owner_id: identity, agent_id: agent_id, runner: runner, evidence_id: evidence_id,
                                        domain: preference[:domain], value: preference[:value], source: preference[:source])
              result.merge(updated: result[:stored])
            end

            def observation_counts(agent_id: nil, **)
              agent_id = local_agent_id(agent_id)
              preferences = settings[:preferences]
              Legion::Extensions::Mesh::Helpers::Validation.validate_preferences!(preferences: preferences)
              limit = preferences[:max_tracked_owners]
              @state_lock.synchronize do
                (@observations.size - limit).times { @observations.shift }
                @observations.each_with_object({}) do |((agent, owner), count), counts|
                  counts[owner.dup] = count if agent == agent_id
                end
              end
            end

            def inferred_preferences(owner_id:, agent_id: nil, runner: nil, **)
              effective_preferences(owner_id: owner_id, agent_id: agent_id, runner: runner).reject { |item| item[:source] == 'explicit' }
            end

            def clear_observations!(**)
              @state_lock.synchronize do
                @observations.clear
                @event_windows.clear
              end
              nil
            end

            alias clear_observations clear_observations!

            # lex-agentic-memory and legion-gaia are independent optional plugins.
            def memory_available?(**)
              !defined?(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces).nil?
            end

            def memory_runner(**)
              Legion::Extensions::Agentic::Memory::Trace::Runners::Traces
            end

            def valid_scope?(agent_id:, owner_id:, **)
              return false if [agent_id, owner_id].any? { |id| !id.is_a?(String) || id.empty? || id.strip != id || id.bytesize > 512 }

              agent_id != 'default' && !%w[anonymous unknown].include?(owner_id)
            end

            def blocked?(owner_id:, **)
              return false unless defined?(Legion::Gaia::BondRegistry)

              # GAIA 0.12.0 exposes the lifecycle check. A legacy registry cannot
              # confirm consent, so refuse private reads and writes but allow erasure.
              return true unless Legion::Gaia::BondRegistry.respond_to?(:blocked?)

              Legion::Gaia::BondRegistry.blocked?(identity: owner_id)
            end

            private

            def apply_overrides!(profile:, winners:, overrides:, owner_id:, agent_id:)
              weights = settings[:preferences][:source_confidence]

              Array(overrides).each do |override|
                next unless override.is_a?(Hash) && matches_owner?(override, owner_id.to_s, agent_id)
                next if override[:revoked] || override[:status].to_s == 'revoked'

                if override[:domain].to_s.match?(/\Acustom:[a-z0-9_-]{1,64}\z/) && override[:source].to_s == 'explicit'
                  profile[:custom][override[:domain].to_s.delete_prefix('custom:')] = override[:value].to_s
                  profile[:sources] << :explicit
                  next
                end

                item = normalize_preference(domain: override[:domain], value: override[:value], source: override[:source])
                next unless item

                current = winners[item[:domain]]
                next if current && weights[current[:source].to_sym] > weights[item[:source].to_sym]

                winners[item[:domain]] = item
              end
            end

            def typed_defaults(values:)
              raise ArgumentError, 'preferences.defaults must be a hash' unless values.is_a?(Hash)
              raise ArgumentError, 'preferences.defaults contains an invalid domain' unless (values.keys - VALID_VALUES.keys.map(&:to_sym)).empty?

              VALID_VALUES.to_h do |domain, allowed|
                selected = values[domain.to_sym]
                value = allowed.find { |candidate| candidate.to_s == selected.to_s }
                raise ArgumentError, "invalid preferences.defaults.#{domain}" unless value

                [domain.to_sym, value]
              end
            end

            def trim_replies(replies, limit)
              (replies.size - limit).times { discard_reply(replies, replies.each_key.first) }
            end

            def discard_reply(replies, key)
              entry = replies.delete(key)
              local_cache_delete(entry[:reference]) if entry && entry[:reference] && local_cache_connected?
            end

            def count_observation(agent_id, owner_id, evidence_id)
              preferences = settings[:preferences]
              Legion::Extensions::Mesh::Helpers::Validation.validate_preferences!(preferences: preferences)
              fingerprint = Digest::SHA256.hexdigest(evidence_id.to_s) unless evidence_id.to_s.strip.empty?
              key = [agent_id.dup, owner_id.dup]
              @state_lock.synchronize do
                if fingerprint
                  scope = event_scope(agent_id, owner_id)
                  next false unless remember_event(@event_windows, scope, fingerprint, preferences[:max_recent_events])
                end

                count = @observations.delete(key).to_i
                (@observations.size - preferences[:max_tracked_owners] + 1).times { @observations.shift }
                @observations[key] = count + 1
                true
              end
            end

            def event_scope(agent_id, owner_id)
              Digest::SHA256.hexdigest(json_dump([agent_id, owner_id]))
            end

            # Counters can shrink immediately. Only opaque fingerprints remain
            # for the original replay window, even if its owner counter leaves.
            def remember_event(windows, scope, fingerprint, window)
              seen = windows[scope]
              return false if seen&.key?(fingerprint)

              windows.delete(scope)
              ceiling = Legion::Extensions::Mesh::PREFERENCE_LIMITS[:max_tracked_owners]
              windows.shift if windows.size >= ceiling
              seen ||= {}
              seen.transform_values! { |remaining| remaining - 1 }
              seen.delete_if { |_event, remaining| remaining.zero? }
              seen[fingerprint] = window
              windows[scope] = seen
              true
            end

            def matches_owner?(record, owner_id, agent_id)
              return false unless record.keys.all?(Symbol)
              return false if record[:agent_id] && record[:agent_id].to_s != agent_id

              %i[identity identity_principal_id principal_id owner_id].all? { |key| record[key].nil? || record[key].to_s == owner_id }
            end

            def owner_default?(record, owner_id, agent_id)
              return false unless observation_matches?(record, owner_id, agent_id)
              return false if record[:revoked] || record[:status].to_s == 'revoked'

              %i[scope conversation_id project_id].none? { |key| record[key] }
            end

            def observation_matches?(signals, identity, agent_id)
              return false unless signals.is_a?(Hash) && matches_owner?(signals, identity, agent_id)
              return false if signals.values_at(*INDIRECT).any?
              return false unless %w[user human].include?(signals.fetch(:role, :user).to_s)

              signals[:source_type].nil? || signals[:source_type].to_s == 'human_direct'
            end

            def local_agent_id(agent_id)
              return agent_id.to_s unless agent_id.nil?

              # Both plugins can be loaded partially. GAIA 0.12.0 supplies the
              # host identity and lex-agentic-memory 0.2.3 can derive local scope.
              return Legion::Gaia.agent_id.to_s if defined?(Legion::Gaia) && Legion::Gaia.respond_to?(:agent_id)
              if defined?(Legion::Extensions::Agentic::Memory::Trace) && Legion::Extensions::Agentic::Memory::Trace.respond_to?(:local_scope)
                return Legion::Extensions::Agentic::Memory::Trace.local_scope(agent_id: nil, identity: nil).agent_id
              end

              ''
            end

            def history_for(owner_id:, agent_id:, runner:)
              agent_id = local_agent_id(agent_id)
              runner ||= memory_runner if memory_available?
              Legion::Extensions::Mesh::Helpers::PreferenceProfile::History.new(
                owner_id: owner_id.to_s, agent_id: agent_id, runner: runner
              )
            end
          end
        end
      end
    end
  end
end
