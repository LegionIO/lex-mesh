# frozen_string_literal: true

module Legion
  module Extensions
    module Mesh
      # These are hard bounds on in-process data. Operators can choose lower
      # limits without expanding the validated peer or frame protocols.
      PREFERENCE_LIMITS = { max_tracked_owners: 512, max_recent_events: 64, max_query_domains: 16 }.freeze
      MAX_LOCAL_PROOFS = 128

      def self.default_settings(**)
        {
          client_name:  nil,
          capabilities: [],
          gaia_router:  { signing_key_id: nil, router_fingerprint: nil, worker_fingerprints: {}, max_pending: MAX_LOCAL_PROOFS },
          intervals:    { heartbeat: 10, gossip: 15, pending_expiry: 30, silence_watchdog: 15 },
          preferences:  PREFERENCE_LIMITS.merge(
            cache_ttl: 3600, lookup_ttl: 3600, query_ttl: 5, trust_threshold: 0.3,
            defaults: { verbosity: :normal, tone: :professional, format: :structured, technical_depth: :moderate },
            source_confidence: { explicit: 1.0, preference_learning: 0.75, llm_inference: 0.65, observation: 0.55, personality: 0.4 }
          )
        }
      end
    end
  end
end
