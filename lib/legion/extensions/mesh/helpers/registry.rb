# frozen_string_literal: true

require 'monitor'
require 'legion/settings/helper'
require 'legion/extensions/mesh/settings'

module Legion
  module Extensions
    module Mesh
      module Helpers
        class Registry
          include Legion::Settings::Helper

          attr_reader :agents, :capabilities, :messages

          def initialize
            @agents = {}
            @membership_lock = Monitor.new
            @capabilities = Hash.new { |h, k| h[k] = [] }
            @messages = []
          end

          def register_agent(agent_id, capabilities: [], endpoint: nil, source: :native, node: nil, **)
            capabilities = capabilities.uniq
            @membership_lock.synchronize do
              # An explicit registration may replace the initial heartbeat's capabilities.
              previous = @agents[agent_id]
              previous[:capabilities].each { |cap| @capabilities[cap].delete(agent_id) } if previous
              @agents[agent_id] = {
                agent_id:      agent_id,
                capabilities:  capabilities,
                endpoint:      endpoint,
                source:        source,
                node:          node || local_node_name,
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

              agent[:capabilities].each { |cap| @capabilities[cap].delete(agent_id) }
              agent
            end
          end

          def heartbeat(agent_id, **)
            @membership_lock.synchronize do
              agent = @agents[agent_id]
              unless agent
                return unless agent_id.is_a?(String) && !agent_id.strip.empty? && agent_id == local_node_name

                names = settings.fetch(:capabilities) { Legion::Extensions::Mesh.default_settings.fetch(:capabilities) }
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
            @membership_lock.synchronize do
              @capabilities.fetch(capability, []).filter_map { |id| @agents[id] }
            end
          end

          def route_message(from:, to: nil, capability: nil, pattern: :unicast, payload: {}, hops: 0)
            if hops >= Topology::MAX_HOPS
              return { from: from, to: to, capability: capability, pattern: pattern,
                       payload: payload, hops: hops, at: Time.now.utc,
                       delivered_to: [], rejected: :max_hops_exceeded }
            end

            msg = {
              from: from, to: to, capability: capability,
              pattern: pattern, payload: payload, hops: hops, at: Time.now.utc
            }

            targets = case pattern
                      when :unicast   then to ? [@agents[to]].compact : []
                      when :multicast then capability ? find_by_capability(capability) : []
                      when :broadcast then @agents.values
                      else []
                      end

            msg[:delivered_to] = targets.map { |t| t[:agent_id] }
            @messages << msg
            @messages.shift while @messages.size > 1000
            msg
          end

          def expire_silent_agents(timeout: Legion::Extensions::Mesh::Helpers::Topology::MESH_SILENCE_TIMEOUT, **)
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

          def online_agents
            @agents.values.select { |a| a[:status] == :online }
          end

          def all_agents
            @agents.values
          end

          def count
            @agents.size
          end

          private

          def local_node_name(**)
            Legion::Settings.dig(:client, :name)
          end
        end
      end
    end
  end
end
