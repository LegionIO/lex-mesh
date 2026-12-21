# frozen_string_literal: true

require 'time'
require 'legion/transport'
require 'legion/extensions/mesh/settings'
require 'legion/extensions/mesh/helpers/topology'
require 'legion/extensions/mesh/helpers/registry'
require 'legion/extensions/mesh/helpers/peer_table'
require 'legion/extensions/mesh/transport/exchanges/fanout'
require 'legion/extensions/mesh/transport/messages/mesh_departure'
require 'legion/extensions/mesh/transport/messages/mesh_conflict'
require 'legion/extensions/mesh/transport/messages/gossip'

module Legion
  module Extensions
    module Mesh
      module Runners
        module Mesh
          REGISTRY_INIT_LOCK = Mutex.new
          private_constant :REGISTRY_INIT_LOCK

          extend self
          include Legion::Settings::Helper
          include Legion::Transport::Helper

          def register(agent_id:, capabilities: [], endpoint: nil, **)
            mesh_registry.register_agent(agent_id, capabilities: capabilities, endpoint: endpoint)
            log.info "[mesh] registered: agent=#{agent_id} capabilities=#{capabilities.join(',')}"
            { registered: true, agent_id: agent_id }
          end

          def unregister(agent_id:, **)
            result = mesh_registry.unregister_agent(agent_id)
            if result
              log.info "[mesh] unregistered: agent=#{agent_id}"
              publish_mesh_departure(agent_id: agent_id, capabilities: result[:capabilities] || [])
              { unregistered: true }
            else
              log.debug "[mesh] unregister failed: agent=#{agent_id} not found"
              { error: :not_found }
            end
          end

          def heartbeat(agent_id:, **)
            result = mesh_registry.heartbeat(agent_id)
            log.debug "[mesh] heartbeat: agent=#{agent_id} alive=#{!result.nil?}"
            result ? { alive: true } : { error: :not_registered }
          end

          def send_message(from:, to: nil, capability: nil, pattern: :unicast, payload: {}, hops: 0, **)
            return { error: :invalid_pattern } unless Legion::Extensions::Mesh::Helpers::Topology.valid_pattern?(pattern)

            msg = mesh_registry.route_message(from: from, to: to, capability: capability,
                                              pattern: pattern, payload: payload, hops: hops)
            return { sent: false, error: msg[:rejected], delivered_to: [], count: 0 } if msg[:rejected]

            count = msg[:delivered_to].size
            log.debug "[mesh] message: from=#{from} pattern=#{pattern} delivered=#{count} to=#{msg[:delivered_to].join(',')}"
            { sent: true, delivered_to: msg[:delivered_to], count: count }
          end

          def find_agents(capability:, **)
            agents = mesh_registry.find_by_capability(capability)
            log.debug "[mesh] find: capability=#{capability} found=#{agents.size}"
            { agents: agents.map { |a| a[:agent_id] }, count: agents.size }
          end

          def mesh_status(**)
            online = mesh_registry.online_agents
            total = mesh_registry.count
            msgs = mesh_registry.messages.size
            log.debug "[mesh] status: total=#{total} online=#{online.size} messages=#{msgs}"
            { total: total, online: online.size, message_count: msgs }
          end

          def expire_silent_agents(**)
            expired = mesh_registry.expire_silent_agents
            expired.each do |agent_id|
              log.info "[mesh] expired silent agent: #{agent_id}"
            end
            { success: true, expired: expired, count: expired.size }
          end

          def publish_gossip(**)
            expired = peer_table.expire
            registry = mesh_registry

            Array(expired).each do |agent_id|
              result = registry.unregister_agent(agent_id)
              if result
                log.info "[mesh] ttl-expired agent unregistered from registry: agent=#{agent_id}"
              else
                log.debug "[mesh] ttl-expired agent not found in registry: agent=#{agent_id}"
              end
            end
            peers = registry.all_agents.first(settings[:gossip][:max_peers_per_message]).map do |agent|
              agent.slice(:agent_id, :capabilities, :node, :source, :status, :generation,
                          :last_seen, :registered_at).transform_values { |v| v.is_a?(Time) ? v.to_s : v }
            end

            @gossip_round = (@gossip_round || 0) + 1
            publish_gossip_message(peers)
            { success: true, peers_broadcast: peers.size, gossip_round: @gossip_round }
          rescue IOError, SystemCallError, Timeout::Error, Legion::Transport::EncryptionNotReady, Legion::Transport::PayloadTooLarge => e
            handle_exception(e, level: :warn, operation: :publish_gossip)
            { success: false, reason: :error }
          end

          def merge_gossip(incoming_peers:, sender: nil, **)
            registry = mesh_registry
            local_node = settings[:client_name]
            conflict_agents = []
            merged = 0
            incoming_peers.each do |raw_peer|
              peer = raw_peer.transform_keys(&:to_sym)
              current = registry.agents[peer[:agent_id]]
              if peer[:node] == local_node || peer[:agent_id] == local_node || (current && current[:node] == local_node)
                next if local_gossip_echo?(peer: peer, current: current, local_node: local_node)

                conflict_agents << peer[:agent_id] if sender && sender != local_node
                next
              end
              merged += 1 if upsert_remote_peer(peer, registry)
            end

            if conflict_agents.any?
              publish_mesh_conflict(local_node: local_node, conflicting_node: sender,
                                    conflict_agents: conflict_agents)
            end

            { success: true, merged: merged, total_peers: incoming_peers.size, conflicts: conflict_agents.size }
          end

          def dispatch_gossip_message(type: nil, sender: nil, peers: [], **)
            case type
            when 'mesh_gossip'
              merge_gossip(incoming_peers: peers, sender: sender)
            else
              { success: false, error: "unknown gossip message type: #{type}" }
            end
          end

          private

          # Gossip carries the whole peer list. A relay can return a registration
          # that originated here without claiming ownership of the agent.
          def local_gossip_echo?(peer:, current:, local_node:, **)
            same_owner = current && current[:node] == local_node && peer[:node] == local_node
            generation = peer[:generation]
            # Generation counters restart at one. Gossip timestamps have second precision.
            same_owner && generation.is_a?(Integer) && generation.positive? &&
              (generation <= current[:generation] ||
                (peer[:last_seen] && parse_last_seen(peer[:last_seen]).to_i < current[:registered_at].to_i))
          end

          def publish_mesh_departure(agent_id:, capabilities:)
            return unless transport_connected?

            Legion::Extensions::Mesh::Transport::Messages::MeshDeparture.new(
              agent_id: agent_id, capabilities: capabilities
            ).publish
            log.debug "[mesh] departure signal published: agent=#{agent_id}"
          rescue IOError, SystemCallError, Timeout::Error, Legion::Transport::EncryptionNotReady, Legion::Transport::PayloadTooLarge => e
            handle_exception(e, level: :warn, operation: :publish_mesh_departure)
          end

          def publish_gossip_message(peers)
            return unless transport_connected?

            Legion::Extensions::Mesh::Transport::Messages::Gossip.new(
              sender:       settings[:client_name],
              gossip_round: @gossip_round,
              peers:        peers
            ).publish
          end

          def publish_mesh_conflict(local_node:, conflicting_node:, conflict_agents:)
            return unless transport_connected?

            Legion::Extensions::Mesh::Transport::Messages::MeshConflict.new(
              local_node:       local_node,
              conflicting_node: conflicting_node,
              conflict_agents:  conflict_agents
            ).publish
            log.warn "[mesh] split-brain detected: node=#{conflicting_node} claims agents on #{local_node}: #{conflict_agents.join(',')}"
          rescue IOError, SystemCallError, Timeout::Error, Legion::Transport::EncryptionNotReady, Legion::Transport::PayloadTooLarge => e
            handle_exception(e, level: :warn, operation: :publish_mesh_conflict)
          end

          def upsert_remote_peer(peer, registry)
            peer_table.upsert(peer[:agent_id], peer)
            local = registry.agents[peer[:agent_id]]
            if local.nil?
              registry.register_agent(
                peer[:agent_id],
                capabilities: (peer[:capabilities] || []).map(&:to_sym),
                source:       (peer[:source] || :native).to_sym,
                node:         peer[:node]
              )
              entry = registry.agents[peer[:agent_id]]
              entry[:generation] = peer[:generation] || 1
              entry[:last_seen] = parse_last_seen(peer[:last_seen])
              true
            elsif (peer[:generation] || 0) > (local[:generation] || 0)
              local.merge!(peer.slice(:capabilities, :status, :generation))
              local[:capabilities] = (local[:capabilities] || []).map(&:to_sym)
              local[:last_seen] = parse_last_seen(peer[:last_seen])
              true
            end
          end

          def parse_last_seen(value)
            if value.nil?
              Time.now.utc
            elsif value.is_a?(Time)
              value
            else
              Time.parse(value.to_s)
            end
          rescue ArgumentError => e
            handle_exception(e, level: :warn, operation: :parse_last_seen)
            Time.now.utc
          end

          def mesh_registry(**)
            @mesh_registry || REGISTRY_INIT_LOCK.synchronize do
              @mesh_registry ||= Legion::Extensions::Mesh::Helpers::Registry.new # rubocop:disable Legion/Singleton/UseInstance
            end
          end

          def peer_table
            @peer_table ||= Legion::Extensions::Mesh::Helpers::PeerTable.new
          end
        end
      end
    end
  end
end
