# frozen_string_literal: true

require 'legion/settings'

module Legion
  module Extensions
    module Mesh
      # Fixed protocol bounds. A deployment can set smaller in-process limits.
      PREFERENCE_LIMITS = { max_tracked_owners: 512, max_recent_events: 64, max_query_domains: 16 }.freeze
      MAX_LOCAL_PROOFS = 128
      PREFERENCE_SOURCES = %i[explicit preference_learning llm_inference observation personality].freeze

      def self.default_settings(**)
        {
          client_name:      nil,
          capabilities:     [],
          goal_providers:   [],
          trusted_peers:    [],
          peer_rate_limit:  100,
          peer_rate_window: 60,
          silence_timeout:  30,
          task_request:     { timeout: 30 },
          routing:          { max_hops: 3, message_history_limit: 1000 },
          delegation:       { max_depth: 3, max_active_per_agent: 10 },
          gossip:           { max_peers_per_message: 100, peer_ttl: 60 },
          gaia_router:      { signing_key_id: nil, router_fingerprint: nil, worker_fingerprints: {}, max_pending: MAX_LOCAL_PROOFS },
          intervals:        { heartbeat: 10, gossip: 15, pending_expiry: 30, silence_watchdog: 15 },
          preferences:      PREFERENCE_LIMITS.merge(
            cache_ttl: 3600, lookup_ttl: 3600, query_ttl: 5, trust_threshold: 0.3,
            defaults: { verbosity: :normal, tone: :professional, format: :structured, technical_depth: :moderate },
            source_confidence: { explicit: 1.0, preference_learning: 0.75, llm_inference: 0.65, observation: 0.55, personality: 0.4 }
          )
        }
      end
    end
  end
end

# Standalone clients and GAIA can load individual helpers before host discovery.
Legion::Settings.get.load_module_settings(extensions: { mesh: Legion::Extensions::Mesh.default_settings })
