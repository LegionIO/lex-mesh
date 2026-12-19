# frozen_string_literal: true

require 'concurrent/hash'
require 'digest/sha2'
require 'securerandom'
require 'legion/cache'
require 'legion/json'
require 'legion/logging'
require 'legion/extensions/mesh/helpers/preference_profile/history'
require 'legion/extensions/mesh/helpers/preference_profile/turn'

module Legion
  module Extensions
    module Mesh
      module Helpers
        module PreferenceProfile
          DEFAULTS = {
            verbosity:       :normal,
            tone:            :professional,
            format:          :structured,
            technical_depth: :moderate
          }.freeze

          VALID_VALUES = {
            'verbosity'       => %i[terse concise normal detailed verbose].freeze,
            'tone'            => %i[casual conversational professional formal].freeze,
            'format'          => %i[plain structured markdown].freeze,
            'technical_depth' => %i[high_level moderate deep implementation].freeze
          }.freeze

          SOURCE_CONFIDENCE = {
            'explicit'            => 1.0,
            'preference_learning' => 0.75,
            'llm_inference'       => 0.65,
            'observation'         => 0.55,
            'personality'         => 0.4,
            'defaults'            => 0.0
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

          MESH_CACHE_TTL = 3600
          PEER_FIELDS = %w[verbosity tone format technical_depth personality custom sources resolved_at].freeze
          INDIRECT = %i[quoted forwarded attachment document generated incognito internal replay replayed tool_call_id tool_result
                        instructions system_prompt partner_context_items].freeze
          MAX_TRACKED_OWNERS = 512
          MAX_RECENT_EVENTS = 64
          @state_lock = Mutex.new
          @observations = Concurrent::Hash.new
          @peer_responses = Concurrent::Hash.new

          class << self
            include Legion::Cache::Helper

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
              return unless SOURCE_CONFIDENCE.key?(source) && source != 'defaults'

              { domain: domain, value: value, source: source, confidence: SOURCE_CONFIDENCE.fetch(source) }
            end

            def default_profile(**)
              DEFAULTS.merge(personality: nil, custom: {}, sources: [:defaults], resolved_at: Time.now)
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
                next if current && SOURCE_CONFIDENCE.fetch(current[:source]) > item[:confidence]

                winners[item[:domain]] = item
              end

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
              history_for(owner_id: owner_id, agent_id: agent_id, runner: runner).effective
            end

            def fetch_preference_traces(owner_id:, agent_id: nil, runner: nil, **)
              effective_preferences(owner_id: owner_id, agent_id: agent_id, runner: runner)
            end

            def parse_preference_trace(trace:, **)
              Legion::Extensions::Mesh::Helpers::PreferenceProfile::History.parse(trace: trace)&.slice(:domain, :value, :source, :confidence)
            end

            def store_preference(owner_id:, domain:, value:, source: 'explicit', agent_id: nil, runner: nil, evidence_id: nil, **context)
              agent_id = local_agent_id(agent_id)
              return { stored: false, reason: :invalid_scope } unless owner_default?(context, owner_id.to_s, agent_id)

              preference = normalize_preference(domain: domain, value: value, source: source)
              return { stored: false, reason: :invalid_preference } unless preference

              history_for(owner_id: owner_id, agent_id: agent_id, runner: runner).store(preference: preference, evidence_id: evidence_id)
            end

            def clear_preferences!(owner_id:, source: nil, agent_id: nil, runner: nil, **)
              history_for(owner_id: owner_id, agent_id: agent_id, runner: runner).clear!(source: source)
            end

            alias clear_preferences clear_preferences!

            def erase_partner!(identity:, agent_id: nil, runner: nil, **)
              owner_id = identity.to_s
              agent_id = local_agent_id(agent_id)
              result = clear_preferences!(owner_id: owner_id, agent_id: agent_id, runner: runner)
              @state_lock.synchronize { @observations.delete([agent_id, owner_id]) }
              clear_mesh_cache!(agent_id: owner_id)
              { erased: result[:cleared], identity: owner_id, traces_deleted: result[:count] || 0, reason: result[:reason] }.compact
            end

            def preference_instructions(profile:, **)
              explicit = Array(profile[:explicit_domains])
              lines = INSTRUCTION_MAP.filter_map do |domain, value_map|
                current = profile[domain]
                value_map[current] if current != DEFAULTS[domain] || explicit.include?(domain)
              end

              lines.join(' ') unless lines.empty?
            end

            def local_cache_default_ttl(**)
              MESH_CACHE_TTL
            end

            # Only public, validated replies enter the local tier. The bounded
            # response index keeps standalone clients usable without a cache driver.
            def store_mesh_profile(agent_id:, profile:, source_agent_id:, **)
              key = agent_id.to_s
              return { stored: false, reason: :identity_mismatch } if key.strip.empty? || key != source_agent_id.to_s
              return { stored: false, reason: :invalid_profile } unless peer_profile?(profile: profile)

              fields = public_fields(profile: profile)
              @state_lock.synchronize do
                discard_reply(@peer_responses, key)
                discard_reply(@peer_responses, @peer_responses.each_key.first) if @peer_responses.size >= MAX_TRACKED_OWNERS

                reference = ":peer:#{SecureRandom.uuid}"
                entry = { received_at: Time.now }
                if local_cache_connected? && local_cache_set(reference, fields)
                  entry[:reference] = reference
                else
                  entry[:profile] = fields
                end
                @peer_responses[key] = entry
              end
              { stored: true, agent_id: key, origin: :mesh_transfer }
            end

            def cached_mesh_profile(agent_id:, ttl: MESH_CACHE_TTL, **)
              key = agent_id.to_s
              @state_lock.synchronize do
                entry = @peer_responses[key]
                next unless entry

                if Time.now - entry[:received_at] >= ttl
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

            def for_agent(agent_id:, ttl: MESH_CACHE_TTL, **)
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
              domains.first(16).filter_map do |domain|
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

              runner = Object.new.extend(Legion::Extensions::Agentic::Self::Personality::Runners::Personality)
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
              return { updated: false, reason: :missing_scope } unless valid_scope?(agent_id: agent_id, owner_id: identity)
              return { updated: false, reason: :identity_blocked } if blocked?(owner_id: identity)
              return { updated: false, reason: :identity_mismatch } unless observation_matches?(signals, identity, agent_id)

              evidence_id = signals[:observed_exchange_id] || signals[:feedback_id] || signals[:exchange_id]
              new_event = count_observation(agent_id, identity, evidence_id)
              preference = signals[:preference]
              return { updated: new_event } if preference.nil?
              return { updated: false, reason: :invalid_scope } unless preference.is_a?(Hash) && owner_default?(preference, identity, agent_id)

              result = store_preference(owner_id: identity, agent_id: agent_id, runner: runner, evidence_id: evidence_id,
                                        domain: preference[:domain], value: preference[:value], source: preference[:source])
              result.merge(updated: new_event && result[:stored])
            end

            def observation_counts(agent_id: nil, **)
              agent_id = local_agent_id(agent_id)
              @state_lock.synchronize do
                @observations.each_with_object({}) do |((agent, owner), entry), counts|
                  counts[owner.dup] = entry[:count] if agent == agent_id
                end
              end
            end

            def inferred_preferences(owner_id:, agent_id: nil, runner: nil, **)
              effective_preferences(owner_id: owner_id, agent_id: agent_id, runner: runner).reject { |item| item[:source] == 'explicit' }
            end

            def clear_observations!(**)
              @state_lock.synchronize { @observations.clear }
              nil
            end

            alias clear_observations clear_observations!

            # lex-agentic-memory and legion-gaia are independent optional plugins.
            def memory_available?(**)
              !defined?(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces).nil?
            end

            def memory_runner(**)
              Object.new.extend(Legion::Logging::Helper).extend(Legion::Extensions::Agentic::Memory::Trace::Runners::Traces)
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

            def discard_reply(replies, key)
              entry = replies.delete(key)
              local_cache_delete(entry[:reference]) if entry && entry[:reference] && local_cache_connected?
            end

            def count_observation(agent_id, owner_id, evidence_id)
              fingerprint = Digest::SHA256.hexdigest(evidence_id.to_s) unless evidence_id.to_s.strip.empty?
              key = [agent_id.dup, owner_id.dup]
              @state_lock.synchronize do
                entry = @observations.delete(key) || { count: 0, seen: {} }
                @observations.shift if @observations.size >= MAX_TRACKED_OWNERS
                @observations[key] = entry
                next false if fingerprint && entry[:seen].key?(fingerprint)

                entry[:count] += 1
                entry[:seen][fingerprint] = true if fingerprint
                entry[:seen].shift if entry[:seen].size > MAX_RECENT_EVENTS
                true
              end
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
