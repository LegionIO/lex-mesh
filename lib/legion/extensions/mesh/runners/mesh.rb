# frozen_string_literal: true

require 'time'
require 'legion/transport'
require 'legion/extensions/mesh/settings'
require 'legion/extensions/mesh/helpers/topology'
require 'legion/extensions/mesh/helpers/registry'
require 'legion/extensions/mesh/transport/exchanges/fanout'
require 'legion/extensions/mesh/transport/messages/mesh_departure'
require 'legion/extensions/mesh/transport/messages/mesh_conflict'
require 'legion/extensions/mesh/transport/messages/gossip'

module Legion
  module Extensions
    module Mesh
      module Runners
        module Mesh
          extend self
          include Legion::Settings::Helper
          include Legion::Transport::Helper

          def register(agent_id:, capabilities: [], endpoint: nil, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            log.debug { "action=register agent=#{agent_id} capabilities=#{capabilities.size} endpoint_present=#{!endpoint.nil?}" }
            mesh_registry.register_agent(agent_id, capabilities: capabilities, endpoint: endpoint)
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.info "[mesh] registered: agent=#{agent_id} capabilities=#{capabilities.join(',')} elapsed_ms=#{elapsed_ms}"
            { registered: true, agent_id: agent_id }
          end

          def unregister(agent_id:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            log.debug { "action=unregister agent=#{agent_id}" }
            result = mesh_registry.unregister_agent(agent_id) { |notice| publish_mesh_departure(notice: notice) }
            if result
              elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
              log.info "[mesh] unregistered: agent=#{agent_id} elapsed_ms=#{elapsed_ms}"
              { unregistered: true }
            else
              log.debug "[mesh] unregister failed: agent=#{agent_id} not found"
              { error: :not_found }
            end
          end

          def heartbeat(agent_id:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            result = mesh_registry.heartbeat(agent_id)
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.debug "[mesh] heartbeat: agent=#{agent_id} alive=#{!result.nil?} elapsed_ms=#{elapsed_ms}"
            result ? { alive: true } : { error: :not_registered }
          end

          def send_message(from:, to: nil, capability: nil, pattern: :unicast, payload: {}, hops: 0, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            log.debug { "action=send_message from=#{from} to=#{to} pattern=#{pattern} capability=#{capability} hops=#{hops}" }
            unless Legion::Extensions::Mesh::Helpers::Topology.valid_pattern?(pattern)
              log.warn "action=send_message status=rejected reason=invalid_pattern pattern=#{pattern}"
              return { error: :invalid_pattern }
            end

            msg = mesh_registry.route_message(from: from, to: to, capability: capability,
                                              pattern: pattern, payload: payload, hops: hops)
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            if msg[:rejected]
              log.warn "action=send_message status=rejected reason=#{msg[:rejected]} elapsed_ms=#{elapsed_ms}"
              return { sent: false, error: msg[:rejected], delivered_to: [], count: 0 }
            end

            count = msg[:delivered_to].size
            log.debug "[mesh] message: from=#{from} pattern=#{pattern} delivered=#{count} to=#{msg[:delivered_to].join(',')}"
            log.info "action=send_message status=routed pattern=#{pattern} recipients=#{count} elapsed_ms=#{elapsed_ms}"
            { sent: true, delivered_to: msg[:delivered_to], count: count }
          end

          def find_agents(capability: nil, list: false, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            log.debug { "action=find_agents capability=#{capability} list=#{list}" }
            agents = if list == true && capability.nil?
                       mesh_registry.online_agents
                     else
                       mesh_registry.find_by_capability(capability)
                     end
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.debug "[mesh] find: capability=#{capability} found=#{agents.size} elapsed_ms=#{elapsed_ms}"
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
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            expired = mesh_registry.expire_silent_agents
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.debug { "action=expire_silent_agents expired=#{expired.size} elapsed_ms=#{elapsed_ms}" }
            expired.each do |agent_id|
              log.info "[mesh] expired silent agent: #{agent_id}"
            end
            { success: true, expired: expired, count: expired.size }
          end

          def publish_gossip(**)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            registry = mesh_registry
            registry.expire_peers { |notice| publish_mesh_departure(notice: notice) }
            limit = settings[:gossip][:max_peers_per_message]
            log.debug { "action=publish_gossip max_peers=#{limit}" }
            peers = registry.all_agents.first(limit).map do |agent|
              agent.slice(:agent_id, :capabilities, :node, :source, :status, :generation,
                          :last_seen, :registered_at).transform_values { |v| v.is_a?(Time) ? v.iso8601(9) : v }
            end

            @gossip_round = (@gossip_round || 0) + 1
            publication = publish_gossip_message(peers)
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            details = "action=publish_gossip round=#{@gossip_round} peers=#{peers.size} elapsed_ms=#{elapsed_ms}"
            if publication.is_a?(Hash) && publication[:reason] == :no_transport
              log.debug "#{details} status=skipped reason=no_transport"
            elsif publication.is_a?(Hash) && publication[:accepted] == false
              log.warn "#{details} status=#{publication[:status]} accepted=false"
            else
              log.info "#{details} status=submitted"
            end
            { success: true, peers_broadcast: peers.size, gossip_round: @gossip_round }
          rescue IOError, SystemCallError, Timeout::Error, Legion::Transport::EncryptionNotReady, Legion::Transport::PayloadTooLarge => e
            handle_exception(e, level: :warn, operation: :publish_gossip)
            { success: false, reason: :error }
          end

          def merge_gossip(incoming_peers:, sender: nil, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            log.debug { "action=merge_gossip sender=#{sender} incoming=#{incoming_peers.size}" }
            registry = mesh_registry
            local_node = settings[:client_name]
            conflict_agents = []
            merged = 0
            incoming_peers.each do |raw_peer|
              next unless gossip_record?(peer: raw_peer)

              peer = raw_peer.transform_keys(&:to_sym)
              current = registry.agents[peer[:agent_id]]
              if peer[:node] == local_node || peer[:agent_id] == local_node || (current && current[:node] == local_node)
                next if local_gossip_echo?(peer: peer, current: current, local_node: local_node)

                conflict_agents << peer[:agent_id] if sender && sender != local_node
                next
              end
              peer[:registered_at] = parse_last_seen(peer[:registered_at])
              merged += 1 if registry.merge_peer(peer: peer, seen_at: parse_last_seen(peer[:last_seen]))
            end

            if conflict_agents.any?
              publish_mesh_conflict(local_node: local_node, conflicting_node: sender,
                                    conflict_agents: conflict_agents)
            end

            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
            log.info "action=merge_gossip incoming=#{incoming_peers.size} merged=#{merged} conflicts=#{conflict_agents.size} elapsed_ms=#{elapsed_ms}"
            { success: true, merged: merged, total_peers: incoming_peers.size, conflicts: conflict_agents.size }
          end

          def dispatch_gossip_message(type: nil, sender: nil, peers: [], **)
            log.debug { "action=dispatch_gossip_message type=#{type} sender=#{sender}" }
            case type
            when 'mesh_gossip'
              merge_gossip(incoming_peers: peers, sender: sender)
            else
              log.warn "action=dispatch_gossip_message status=rejected reason=unknown_type type=#{type}"
              { success: false, error: "unknown gossip message type: #{type}" }
            end
          end

          private

          def gossip_record?(peer:)
            peer.is_a?(Hash) && peer.keys.all? { |key| key.is_a?(String) || key.is_a?(Symbol) }
          end

          # Gossip carries the whole peer list. A relay can return a registration
          # that originated here without claiming ownership of the agent.
          def local_gossip_echo?(peer:, current:, local_node:, **)
            same_owner = current && current[:node] == local_node && peer[:node] == local_node
            generation = peer[:generation]
            # Older gossip senders use second precision.
            same_owner && generation.is_a?(Integer) && generation.positive? &&
              (generation <= current[:generation] || earlier_registration?(peer: peer, current: current))
          end

          def earlier_registration?(peer:, current:)
            seen_at = parse_last_seen(peer[:last_seen])
            seen_at && seen_at.to_i < current[:registered_at].to_i
          end

          def publish_mesh_departure(notice:, **)
            return unless transport_connected?

            result = Legion::Extensions::Mesh::Transport::Messages::MeshDeparture.new(
              **notice, return_result: true, publisher_confirm: true, spool: false
            ).publish
            if result.is_a?(Hash) && result[:accepted] == false
              log.warn "action=publish_mesh_departure transition=#{notice[:transition_id]} status=#{result[:status]} accepted=false"
            else
              log.debug { "action=publish_mesh_departure transition=#{notice[:transition_id]} reason=#{notice[:reason]}" }
            end
          rescue IOError, SystemCallError, Timeout::Error, Legion::Transport::EncryptionNotReady, Legion::Transport::PayloadTooLarge => e
            handle_exception(e, level: :warn, operation: :publish_mesh_departure)
          end

          def publish_gossip_message(peers)
            return { status: :skipped, reason: :no_transport } unless transport_connected?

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

          def parse_last_seen(value)
            case value
            when Time then value
            when String
              value.end_with?(' UTC') ? Time.strptime(value, '%Y-%m-%d %H:%M:%S %Z').utc : Time.iso8601(value)
            end
          rescue ArgumentError => e
            handle_exception(e, level: :warn, operation: :parse_last_seen)
            nil
          end

          def mesh_registry(**)
            Legion::Extensions::Mesh::Helpers::Registry.instance
          end

          def peer_table
            mesh_registry.peer_table
          end
        end
      end
    end
  end
end
