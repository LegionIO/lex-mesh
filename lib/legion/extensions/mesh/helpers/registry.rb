# frozen_string_literal: true

require 'monitor'
require 'digest/sha2'
require 'time'
require 'legion/json/helper'
require 'legion/logging/helper'
require 'legion/extensions/mesh/helpers/peer_table'
require 'legion/extensions/mesh/helpers/validation'

module Legion
  module Extensions
    module Mesh
      module Helpers
        class Registry
          include Legion::Settings::Helper
          include Legion::Logging::Helper
          include Legion::JSON::Helper

          INSTANCE_LOCK = Mutex.new
          private_constant :INSTANCE_LOCK

          # The subscription, heartbeat and job runner can have different
          # receivers. Standalone clients still own separate registries.
          def self.instance(**)
            INSTANCE_LOCK.synchronize { @instance ||= new }
          end

          attr_reader :agents, :capabilities, :peer_table

          def initialize(**)
            @agents = {}
            @departures = {}
            @peer_table = Legion::Extensions::Mesh::Helpers::PeerTable.new
            @membership_lock = Monitor.new
            @capabilities = Hash.new { |h, k| h[k] = [] }
            @messages = []
          end

          def register_agent(agent_id, capabilities: [], endpoint: nil, source: :native, node: nil, **)
            capabilities = capabilities.map(&:to_sym).uniq
            @membership_lock.synchronize do
              # An explicit registration may replace the initial heartbeat's capabilities.
              previous = @agents[agent_id]
              prune_departures(now: Time.now.utc, config: settings) if @departures.key?(agent_id)
              predecessor = previous || @departures.delete(agent_id)
              @peer_table.remove(agent_id)
              previous[:capabilities].each { |cap| @capabilities[cap].delete(agent_id) } if previous
              @agents[agent_id] = {
                agent_id:      agent_id,
                capabilities:  capabilities,
                endpoint:      endpoint,
                source:        source,
                node:          node.nil? ? settings[:client_name] : node,
                generation:    predecessor ? predecessor[:generation] + 1 : 1,
                registered_at: Time.now.utc,
                last_seen:     Time.now.utc,
                status:        :online
              }
              capabilities.each { |cap| @capabilities[cap] << agent_id }
            end
          end

          def unregister_agent(agent_id, **)
            agent, notice = @membership_lock.synchronize do
              agent = @agents[agent_id]
              return nil unless agent

              peer = @peer_table.remove(agent_id)
              [agent, remove_member(agent: agent, peer: peer, reason: 'unregistered')]
            end
            yield notice if block_given? && notice && departure_current?(notice: notice)
            agent
          end

          def heartbeat(agent_id, **)
            @membership_lock.synchronize do
              agent = @agents[agent_id]
              unless agent
                return unless agent_id.is_a?(String) && !agent_id.strip.empty? && agent_id == settings[:client_name]

                names = settings[:capabilities]
                unless names.is_a?(Array) && names.all? { |name| (name.is_a?(String) || name.is_a?(Symbol)) && !name.to_s.strip.empty? }
                  raise ArgumentError, 'extensions.mesh.capabilities must be an array of capability names'
                end

                register_agent(agent_id, node: agent_id, capabilities: names.map { |name| name.to_s.strip.to_sym })
                return @agents.fetch(agent_id)[:generation]
              end

              # A local heartbeat may not advance a remote owner's counter.
              return if @peer_table.get(agent_id)

              agent[:last_seen] = Time.now.utc
              agent[:status] = :online
              agent[:generation] = (agent[:generation] || 0) + 1
            end
          end

          def find_by_capability(capability, **)
            @membership_lock.synchronize { live_records(ids: capability_ids(capability: capability)) }
          end

          # Project the current membership, not the historical keys of the
          # reverse index. A retraction can leave an empty index bucket.
          def live_capabilities(**)
            @membership_lock.synchronize do
              live_records(ids: @agents.keys).flat_map { |record| record[:capabilities] }.uniq.sort
            end
          end

          # An explicitly registered but unavailable recipient must not turn
          # into a capability lookup for a different agent.
          def task_target(to:, **)
            @membership_lock.synchronize do
              ids = @agents.key?(to) ? [to] : capability_ids(capability: to)
              live_records(ids: ids).sample&.fetch(:agent_id)
            end
          end

          def merge_peer(peer:, seen_at:, **)
            id, node, generation = peer.values_at(:agent_id, :node, :generation)
            return false unless valid_peer?(id: id, node: node, generation: generation)

            @membership_lock.synchronize do
              config = settings
              return false if [id, node].include?(config[:client_name])

              observed = Time.now.utc
              seen_at, registration = peer_times(seen_at: seen_at, registration: peer[:registered_at], now: observed)
              fresh = peer[:status].to_s == 'online' && fresh_heartbeat?(config: config, seen_at: seen_at, now: observed)
              prune_departures(now: observed, config: config) if @departures.key?(id)
              prior = @peer_table.get(id)
              previous = prior || @departures[id]
              return false unless newer_peer?(peer: peer, previous: previous, registration: registration, seen_at: seen_at, fresh: fresh)

              # Gossip replaces a registration. Only the local heartbeat can
              # refresh liveness without advertising the capability set.
              names = peer.fetch(:capabilities, [])
              source = peer.fetch(:source, :native)
              return false unless valid_advertisement?(names: names, source: source)

              register_agent(id, capabilities: names, node: node, source: source.to_sym)
              record = @agents.fetch(id)
              record.merge!(generation: generation, registered_at: registration || previous&.dig(:registered_at),
                            last_seen: seen_at, status: fresh ? :online : :offline)
              observer = config[:client_name]&.dup&.freeze
              observation = live_observation(fresh: fresh, record: record, prior: prior, node: node, registration: registration)
              @peer_table.upsert(id, record.merge(observed_live: fresh, observer: observer, live_observation: observation))
              true
            end
          end

          def expire_peers(**)
            notices = []
            expired = @membership_lock.synchronize do
              prune_departures(now: Time.now.utc, config: settings) unless @departures.empty?
              @peer_table.expire do |id, peer|
                agent = @agents[id]
                next unless agent && agent[:generation] == peer[:generation] && agent[:node] == peer[:node]

                notice = remove_member(agent: agent, peer: peer, reason: 'expired')
                notices << notice if notice
              end
            end
            notices.each { |notice| yield notice if departure_current?(notice: notice) } if block_given?
            expired
          end

          # Read only explicitly allowed, current gossip. No personal data or
          # work request is sent to a peer, and availability earns no credit.
          def goal_capability(requester:, capability:, **)
            config = settings
            allowed = goal_rules(config: config, requester: requester, capability: capability)
            log.debug { "action=goal_capability rules=#{allowed.size}" }
            if allowed.empty?
              log.debug 'action=goal_capability available=false reason=disabled_or_unconfigured'
              return { available: false }
            end

            silence = config[:silence_timeout]
            Legion::Extensions::Mesh::Helpers::Validation.validate_ttl!(value: silence, key: :silence_timeout)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            result = { available: false }
            @membership_lock.synchronize do
              now = Time.now.utc
              allowed.each do |rule|
                peer = goal_peer(rule: rule, now: now, timeout: silence)
                next unless peer

                result = { available: true, generation: peer[:generation] }
                break
              end
            end
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.debug { "action=goal_capability available=#{result[:available]} generation=#{result[:generation]} elapsed_ms=#{elapsed_ms}" }
            result
          end

          # Only this registry's observed membership can establish a loss.
          # A wire notice, silence or an unknown provider is not evidence.
          def goal_departure(requester:, capability:, **)
            config = settings
            rules = goal_rules(config: config, requester: requester, capability: capability)
            return if rules.empty?

            silence = config[:silence_timeout]
            Legion::Extensions::Mesh::Helpers::Validation.validate_ttl!(value: silence, key: :silence_timeout)
            @membership_lock.synchronize do
              now = Time.now.utc
              prune_departures(now: now, config: config)
              return if rules.any? { |rule| goal_peer(rule: rule, now: now, timeout: silence) }

              matches = rules.filter_map do |rule|
                departure = @departures[rule[:agent_id]]
                next unless departure && departure[:observer] == config[:client_name] && departure[:node] == rule[:node]
                next unless departure[:offers].include?(capability.to_sym)

                departure.slice(:version, :transition_id, :agent_id, :node, :generation, :reason)
              end.uniq
              matches.first.merge(capability: capability.dup.freeze).freeze if matches.one?
            end
          end

          def route_message(from:, to: nil, capability: nil, pattern: :unicast, payload: {}, hops: 0, **)
            routing = settings[:routing]
            Legion::Extensions::Mesh::Helpers::Validation.validate_count!(value: hops, key: :hops)
            Legion::Extensions::Mesh::Helpers::Validation.validate_count!(value: routing[:max_hops], key: :max_hops)
            if hops >= routing[:max_hops]
              return { from: from, to: to, capability: capability, pattern: pattern,
                       payload: payload, hops: hops, at: Time.now.utc,
                       delivered_to: [], rejected: :max_hops_exceeded }
            end

            msg = {
              from: from, to: to, capability: capability,
              pattern: pattern, payload: payload, hops: hops, at: Time.now.utc
            }

            limit = routing[:message_history_limit]
            Legion::Extensions::Mesh::Helpers::Validation.validate_count!(value: limit, key: :message_history_limit)
            @membership_lock.synchronize do
              ids = case pattern
                    when :unicast then unicast_ids(to: to, capability: capability)
                    when :multicast then capability_ids(capability: capability)
                    when :broadcast then @agents.keys
                    else []
                    end
              msg[:delivered_to] = live_records(ids: ids).map { |record| record[:agent_id] }
              return msg.merge(rejected: :no_live_recipient) if msg[:delivered_to].empty?

              @messages << msg
              trim_history!(limit: limit)
            end
            msg
          end

          def messages(**)
            limit = settings[:routing][:message_history_limit]
            Legion::Extensions::Mesh::Helpers::Validation.validate_count!(value: limit, key: :message_history_limit)
            @membership_lock.synchronize do
              trim_history!(limit: limit)
              @messages.dup
            end
          end

          def expire_silent_agents(timeout: settings[:silence_timeout], **)
            Legion::Extensions::Mesh::Helpers::Validation.validate_ttl!(value: timeout, key: :silence_timeout)
            cutoff = Time.now.utc - timeout
            expired = []
            @membership_lock.synchronize do
              @agents.each_value do |agent|
                next unless agent[:status] == :online && agent[:last_seen] < cutoff

                agent[:status] = :offline
                expired << agent[:agent_id]
              end
            end
            expired
          end

          def online_agents(**)
            @membership_lock.synchronize { live_records(ids: @agents.keys) }
          end

          def all_agents(**)
            @membership_lock.synchronize { @agents.values }
          end

          def count(**)
            @membership_lock.synchronize { @agents.size }
          end

          private

          def goal_rules(config:, requester:, capability:)
            allowed = config[:goal_providers]
            Legion::Extensions::Mesh::Helpers::Validation.validate_goal_providers!(providers: allowed)
            local = config[:client_name]
            return [] if config[:enabled] == false || local.to_s.strip.empty?

            allowed.select do |rule|
              rule[:requester] == requester && rule[:capability] == capability && ![rule[:node], rule[:agent_id]].include?(local)
            end
          end

          def goal_peer(rule:, now:, timeout:)
            peer = @agents[rule[:agent_id]]
            return unless peer && peer[:node] == rule[:node] && peer[:capabilities].include?(rule[:capability].to_sym)
            return unless @peer_table.get(rule[:agent_id])&.fetch(:generation) == peer[:generation]

            peer if live?(agent: peer, now: now, timeout: timeout)
          end

          def fresh_heartbeat?(config:, seen_at:, now:)
            return false unless seen_at

            timeout = config[:silence_timeout]
            ttl = config[:gossip][:peer_ttl]
            Legion::Extensions::Mesh::Helpers::Validation.validate_ttl!(value: timeout, key: :silence_timeout)
            Legion::Extensions::Mesh::Helpers::Validation.validate_ttl!(value: ttl, key: :peer_ttl)
            (now - seen_at).between?(0, [timeout, ttl].min)
          end

          # Older relays sometimes set registered_at to their own receipt time.
          # That timestamp cannot establish a newer lifetime for the owner.
          def peer_times(seen_at:, registration:, now:)
            return unless seen_at.is_a?(Time) && seen_at <= now

            registration = nil unless registration.is_a?(Time) && registration <= seen_at
            [seen_at, registration]
          end

          def newer_peer?(peer:, previous:, registration:, seen_at:, fresh:)
            id, node, generation = peer.values_at(:agent_id, :node, :generation)
            current = @agents[id]
            return false if current && current[:node] != node
            return !current || generation > current[:generation] unless previous
            return false if !current && !fresh
            return false if earlier_lifetime?(previous: previous, registration: registration, seen_at: seen_at)

            # A restarted owner may reset its counter. Only an observed newer
            # registration can supersede the old lifetime, even through a relay.
            latest = previous[:last_seen] || previous[:registered_at]
            return true if fresh && registration && latest && registration > latest

            node == previous[:node] && generation > previous[:generation]
          end

          def earlier_lifetime?(previous:, registration:, seen_at:)
            origin = previous[:registered_at]
            origin && [registration, seen_at].compact.any? { |time| time < origin }
          end

          def remove_member(agent:, peer:, reason:)
            id = agent[:agent_id]
            @agents.delete(id)
            agent[:capabilities].each { |cap| @capabilities[cap].delete(id) }
            observation = peer && peer[:generation] == agent[:generation] ? peer[:live_observation] : nil
            return if reason == 'expired' && observation.nil?

            now = Time.now.utc
            config = settings
            generation = agent[:generation]
            origin = agent[:registered_at] || agent[:last_seen]
            identity = json_dump([1, agent[:node], id, origin&.getutc&.iso8601(9), generation])
            notice = { version: 1, transition_id: Digest::SHA256.hexdigest(identity).freeze, agent_id: id.dup.freeze,
                       node: agent[:node]&.dup&.freeze, generation: generation, reason: reason }.freeze
            capabilities = observation || agent[:capabilities]
            @departures[id] = notice.merge(registered_at: agent[:registered_at], last_seen: agent[:last_seen],
                                           removed_at: now, lifetime: config[:gossip][:peer_ttl], observer: peer&.dig(:observer),
                                           offers: observation ? capabilities.dup.freeze : [])
            prune_departures(now: now, config: config)
            notice.merge(departed_at: now.iso8601(9), capabilities: capabilities.dup)
          end

          # A relay can publish newer offline gossip for the same registration.
          # Keep the last live observation until the owner advertises a newer lifetime.
          def same_lifetime?(prior:, node:, registration:)
            return false unless prior && prior[:node] == node

            latest = prior[:last_seen] || prior[:registered_at]
            !latest || !registration || registration <= latest
          end

          def live_observation(fresh:, record:, prior:, node:, registration:)
            return record[:capabilities].dup.freeze if fresh
            return unless same_lifetime?(prior: prior, node: node, registration: registration)

            prior&.dig(:live_observation)
          end

          def prune_departures(now:, config:)
            limit, ttl = config.fetch(:gossip).values_at(:max_peers_per_message, :peer_ttl)
            Legion::Extensions::Mesh::Helpers::Validation.validate_count!(value: limit, key: :max_peers_per_message)
            Legion::Extensions::Mesh::Helpers::Validation.validate_ttl!(value: ttl, key: :peer_ttl)
            @departures.delete_if do |_, entry|
              age = now - entry[:removed_at]
              age.negative? || age >= [entry[:lifetime], ttl].min
            end
            @departures.shift while @departures.size > limit
          end

          def departure_current?(notice:)
            id = notice[:agent_id]
            @membership_lock.synchronize do
              !@agents.key?(id) && (!@departures.key?(id) || @departures[id][:transition_id] == notice[:transition_id])
            end
          end

          def unicast_ids(to:, capability:)
            return [] if to.nil?
            return [] unless capability.nil? || capability_ids(capability: capability).include?(to)

            [to]
          end

          def capability_ids(capability:)
            return [] unless capability.is_a?(String) || capability.is_a?(Symbol)
            return [] if capability.to_s.strip.empty?

            @capabilities.fetch(capability.to_sym, [])
          end

          # Read and filter under the membership monitor so each result
          # describes the same registration and heartbeat snapshot.
          def live_records(ids:)
            config = settings
            return [] if config[:enabled] == false

            timeout = config[:silence_timeout]
            Legion::Extensions::Mesh::Helpers::Validation.validate_ttl!(value: timeout, key: :silence_timeout)
            now = Time.now.utc
            ids.filter_map do |id|
              agent = @agents[id]
              agent if live?(agent: agent, now: now, timeout: timeout)
            end
          end

          def valid_peer?(id:, node:, generation:)
            generation.is_a?(Integer) && generation.positive? &&
              [id, node].all? { |name| name.is_a?(String) && !name.strip.empty? }
          end

          def valid_advertisement?(names:, source:)
            return false unless source.is_a?(String) || source.is_a?(Symbol)

            names.is_a?(Array) && names.all? { |name| (name.is_a?(String) || name.is_a?(Symbol)) && !name.to_s.strip.empty? }
          end

          def live?(agent:, now:, timeout:)
            return false unless agent && agent[:status] == :online && agent[:last_seen].is_a?(Time)
            return false unless (now - agent[:last_seen]).between?(0, timeout)

            remote = @peer_table.get(agent[:agent_id])
            return true unless remote

            ttl = settings[:gossip][:peer_ttl]
            Legion::Extensions::Mesh::Helpers::Validation.validate_ttl!(value: ttl, key: :peer_ttl)
            (now - remote[:last_seen_at]).between?(0, ttl)
          end

          def trim_history!(limit:)
            @messages.shift(@messages.size - limit) if @messages.size > limit
          end
        end
      end
    end
  end
end
