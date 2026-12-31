# frozen_string_literal: true

require 'legion/extensions/mesh/helpers/validation'

module Legion
  module Extensions
    module Mesh
      module Helpers
        class PeerTable
          include Legion::Settings::Helper

          def initialize(ttl: nil, **)
            @ttl = ttl
            @peers = {}
            @mutex = Mutex.new
          end

          def upsert(agent_id, data = {})
            @mutex.synchronize do
              @peers[agent_id] = data.merge(last_seen_at: Time.now.utc)
            end
          end

          def get(agent_id)
            @mutex.synchronize { @peers[agent_id] }
          end

          def all
            @mutex.synchronize { @peers.dup }
          end

          def expire(**, &)
            ttl = @ttl.nil? ? settings[:gossip][:peer_ttl] : @ttl
            Legion::Extensions::Mesh::Helpers::Validation.validate_ttl!(value: ttl, key: :peer_ttl)
            cutoff = Time.now.utc - ttl
            expired = {}
            @mutex.synchronize do
              @peers.each do |id, entry|
                next unless entry[:last_seen_at] < cutoff

                expired[id] = entry
              end
              expired.each_key { |id| @peers.delete(id) }
            end
            expired.each(&) if block_given?
            expired.keys
          end

          def count
            @mutex.synchronize { @peers.size }
          end

          def remove(agent_id)
            @mutex.synchronize { @peers.delete(agent_id) }
          end
        end
      end
    end
  end
end
