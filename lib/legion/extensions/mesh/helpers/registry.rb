# frozen_string_literal: true

require 'monitor'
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
              @peer_table.remove(agent_id)
              previous[:capabilities].each { |cap| @capabilities[cap].delete(agent_id) } if previous
              @agents[agent_id] = {
                agent_id:      agent_id,
                capabilities:  capabilities,
                endpoint:      endpoint,
                source:        source,
                node:          node.nil? ? settings[:client_name] : node,
                generation:    previous ? previous[:generation] + 1 : 1,
                registered_at: Time.now.utc,
                last_seen:     Time.now.utc,
                status:        :online
              }
              capabilities.each { |cap| @capabilities[cap] << agent_id }
            end
          end

          def unregister_agent(agent_id, **)
            @membership_lock.synchronize do
              agent = @agents.delete(agent_id)
              return nil unless agent

              @peer_table.remove(agent_id)
              agent[:capabilities].each { |cap| @capabilities[cap].delete(agent_id) }
              agent
            end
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
              previous = @agents[id]
              return false if [id, node].include?(settings[:client_name])
              return false if previous && (previous[:node] != node || previous[:generation] >= generation)

              # Gossip replaces a registration. Only the local heartbeat can
              # refresh liveness without advertising the capability set.
              names = peer.fetch(:capabilities, [])
              source = peer.fetch(:source, :native)
              return false unless valid_advertisement?(names: names, source: source)

              register_agent(id, capabilities: names, node: node, source: source.to_sym)
              online = peer[:status].to_s == 'online' && seen_at && seen_at <= Time.now.utc
              record = @agents.fetch(id)
              record.merge!(generation: generation, last_seen: seen_at, status: online ? :online : :offline)
              @peer_table.upsert(id, record)
              true
            end
          end

          def expire_peers(**)
            @membership_lock.synchronize do
              @peer_table.expire.each { |id| unregister_agent(id) }
            end
          end

          # Read only explicitly allowed, current gossip. No personal data or
          # work request is sent to a peer, and availability earns no credit.
          def goal_capability(requester:, capability:, **)
            config = settings
            allowed = config[:goal_providers]
            Legion::Extensions::Mesh::Helpers::Validation.validate_goal_providers!(providers: allowed)
            log.debug { "action=goal_capability capability=#{capability} rules=#{allowed.size}" }
            if allowed.empty? || config[:enabled] == false || config[:client_name].to_s.strip.empty?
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
                next unless rule[:requester] == requester && rule[:capability] == capability
                next if rule[:node] == config[:client_name] || rule[:agent_id] == config[:client_name]

                peer = @agents[rule[:agent_id]]
                next unless peer && peer[:node] == rule[:node] && peer[:capabilities].include?(capability.to_sym)
                next unless @peer_table.get(rule[:agent_id])&.fetch(:generation) == peer[:generation]
                next unless live?(agent: peer, now: now, timeout: silence)

                result = { available: true, generation: peer[:generation] }
                break
              end
            end
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.debug { "action=goal_capability available=#{result[:available]} generation=#{result[:generation]} elapsed_ms=#{elapsed_ms}" }
            result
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
