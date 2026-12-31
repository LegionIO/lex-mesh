# Changelog

## [Unreleased]

## [0.4.14] - 2026-12-31

### Fixed
- Retain hosted preference callbacks until the last attached pooled listener cancels. Cancelling one worker no longer retires another worker's pending requests.
- Declare ordinary Mesh runner operations through the host's native definition DSL while retaining standalone loading and existing inputs and result fields. Add explicit `success` outcomes to membership, routing and preference response results.
- Report disconnected and rejected gossip publications as unsuccessful while retaining the selected peer count and round.
- Keep broker queue fixtures compatible with the recorded dead-letter topology used by released Transport 1.4.35.

## [0.4.13] - 2026-12-23

### Fixed
- Drain every GAIA subscription worker on callback-aware hosts, including workers without a session. Multi-worker shutdown and reload can finish with either or both bridge roles attached.
- Retire old departure records on quiet gossip cycles and before local re-registration so an expired counter cannot carry into a new lifetime.
- Keep a restarted peer's new registration distinct from delayed gossip. Reject stale generations after removal and keep a brief silence reversible.
- Preserve a live peer's departure evidence and advertised capabilities across newer non-live gossip in the same registration lifetime.
- Let the hosted preference tracker re-attach pooled listeners for the same client without retiring pending callbacks.
- Let the host drain active gossip, preference and GAIA callbacks during Lite shutdown or reload. Keep the existing cancellation path on hosts before LegionIO 1.9.61.
- Share pending preference callbacks across the current node's hosted runners, listener and expiry job. Keep concurrent first registrations, retire callbacks when the node changes or the active listener detaches, and isolate standalone clients.
- Switch listener ownership atomically so new preference requests can proceed while the previous listener clears its callbacks.
- Recheck a selected worker's requested capability before recording the local route. If the worker withdraws it, cancel the pending task and revoke its delegation.
- Apply current heartbeat and gossip lifetimes under the same registry lock for capability lookup, explicit live lists, unicast, multicast and broadcast.
- Report `sent: false` with `:no_live_recipient` on an empty route. Failed attempts consume no message-history slots. An offline direct task target cannot be replaced by an unrelated agent with a matching capability.

### Added
- Support opt-in Teams delivery receipts on the existing authenticated GAIA worker route. Require a matching worker and an unexpired receipt. Keep receipts separate from conversation input and reject ambiguous channel delivery without retrying the send.
- Emit a versioned `mesh.departure` when an agent unregisters or a previously live peer expires. Let an approved requester check one recent loss locally, with bounded retention and no warning after rejoin or when an alternative is live.
- Report routing, delegation, discovery, preference decisions and GAIA handoff timings through Legion's native logger. Distinguish publication from receiver acceptance and report failed submissions.
- Expose distinct `live_capabilities` for the host's agent card. Use `find_agents(list: true)` to request a live membership list explicitly.

## [0.4.12] - 2026-12-18

### Fixed
- Withdraw earlier capabilities when a newer gossip snapshot omits the list. Keep the peer's current presence and preserve ordinary local heartbeat behavior.
- Share one registry across hosted gossip, heartbeat and discovery. Apply each newer peer generation atomically, retire old capability memberships and exclude offline or stale providers. Standalone clients retain independent registries.
- Apply current Mesh settings to routing hop limits, message retention, heartbeat expiry, gossip peer lifetimes, task deadlines and peer rate windows. Forward the hop count through `send_message` and report rejected delivery without leaving a task pending.
- Keep the positional `parse_preference_trace` call used by earlier GAIA partner models alongside keyword calls.
- Register Mesh defaults once for standalone and pre-discovery use. Read timers, GAIA limits, preferences, trusted peers, delegation and gossip through `extensions.mesh`, including after settings reloads. Move former top-level `mesh` overrides there.
- Use the host-supplied `extensions.mesh.client_name` for heartbeat registration, local gossip ownership and the exclusive preference queue. Bind preferences on the `agent` exchange and retire callbacks when publishing fails.
- Consult the active Social trust map, Self personality and scoped Memory runner. Reject unavailable trust results and peer signatures whose payload disagrees with the signed bytes.
- Ignore relayed copies of a known local registration at the same or an older generation, including stale copies from before restart. Keep the local record authoritative and report conflicting owners, unknown local claims and unexplained newer generations.
- Register the configured local node on its first heartbeat. Preserve registrations on later ticks, reject unknown peers and prevent gossip from claiming the local ID. Optional `extensions.mesh.capabilities` lists the capabilities to advertise at registration and defaults to an empty array.

### Added
- `extensions.mesh.goal_providers` permits a local agent to check a named provider's availability for one capability. The read returns only availability and generation, sends no task and grants no trust or success credit.
- Configure preference defaults, source weights, trust, peer query and cache lifetimes, index sizes, Lite delivery capacity and actor intervals under `extensions.mesh`. Standalone and hosted reads merge partial settings using `legion-settings` 1.4.5 or later.
- Keep outstanding requests, delivery proofs and scoped event replay checks valid across changes in capacity. Increasing cache lifetimes cannot revive expired replies.
- Document the explicit `extensions.mesh.client_name` setting needed for peer queries with LegionIO 1.9.52.
- Mesh now owns GAIA's `agent.<worker_id>` and `gaia.outbound` frame subscriptions. The host activates one receiver per attached role and cancels it during shutdown or reload.
- Private handoff runners verify the active session, destination and worker. They do not create tasks, start chains or expose HTTP or MCP operations.
- Broker traffic now requires separate Vault-backed Ed25519 signing identities, pinned public-key fingerprints and authenticated cluster encryption. Upgrade both endpoints together. Lite remains process-local.
- A temporary exclusive `gaia.outbound.owner` queue prevents concurrent routers from consuming one another's replies. The durable reply queue and worker routing keys are unchanged.
- Require `legion-transport` 1.4.32 or later for confirmed publication and Lite routing, and `legion-crypt` 1.6.0 or later for authenticated encryption. The standalone suite exercises the transport and signing gems without installing the LegionIO host. The optional hosted check uses the same delivery assertions.

## [0.4.11] - 2026-12-18

### Added
- Resolve prior communication preferences, scoped changes and current exceptions in one call to `Legion::Extensions::Mesh::Helpers::PreferenceProfile.for_turn`. Keep supporting references with their choice and leave open-ended knowledge in the data channel.

### Fixed
- Require `legion-cache` 1.3.21, `legion-transport` 1.4.13 and `legion-logging` 1.5.0 or later for the native helpers.
- Use the host-provided client name for preference requests and replies. Leave peer messaging inactive without a local queue identity.
- Keep public peer responses in the local cache when connected. Standalone clients keep a bounded set of validated replies in memory.
- Block private reads and writes when a loaded GAIA registry lacks the 0.12.0 lifecycle check. Scoped erasure remains available.
- Surface attempts to modify frozen preference, trust or transport state.
- Reject peer queries when the optional trust provider fails, and report storage and transport failures without disclosing private data.
- Reject private or model-generated records at the peer profile boundary before caching or invoking a callback.

## [0.4.10] - 2026-12-18

### Fixed
- Resolve one validated communication preference per domain for the exact human and agent. Explicit changes supersede earlier values across memory restoration. Duplicate evidence does not write another trace.
- Read both live JSON and restored hashes from the memory runner. Report failed writes and clears, and restrict clearing to owned preferences matching the requested source.
- Stop inferring style from the channel or direct address. Observation tracking retains bounded counts and event fingerprints without message text.
- Keep private preferences out of peer requests, responses, and caches. Reject private memory providers without explicit agent and owner scoping.
- Render human requests for structured responses, professional tone, normal length, or moderate technical depth while keeping unstated defaults silent.

## [0.4.9] - 2026-12-16

### Fixed
- Scheduled Gossip now declares `function`, the accessor consumed by Core's runner dispatch, so ticks invoke `publish_gossip` instead of passing a missing function (#9).

### Added
- Isolated regression coverage through real Core Every/Base/Runner dispatch and Mesh gossip publication, including the pre-fix declaration as a negative control.

## [0.4.8] - 2026-07-16

### Fixed
- `derive_format` no longer emits `'adaptive'` (not in `VALID_VALUES['format']`); now returns `'structured'` for multi-channel signals, matching the explicit valid set
- `store_preference` serializes payloads with `Legion::JSON.dump` instead of `.to_s` — structured roundtrip replaces fragile string representation
- `parse_preference_trace` tries JSON parse first, falls back to legacy regex for traces stored before this release — existing data continues to parse
- Invalid `Legion/Llm/TaxonomyEnum` cop reference removed from `.rubocop.yml`

### Added
- `parse_preference_payload_json` / `parse_preference_payload_legacy`: two-pass trace parser (JSON primary, regex fallback)
- 8 new specs: JSON payload roundtrip, legacy regex fallback, invalid payload handling, `derive_format` valid-value guard, `clear_preferences` trace deletion, and source-confidence hierarchy

## [0.4.7] - 2026-07-16

### Fixed
- `clear_preferences` was a no-op — now actually deletes all memory traces tagged `owner:<owner_id>` via the memory runner

### Added
- `PreferenceProfile.erase_partner!(identity:)`: removes all preference data for a partner identity — observation counts, observation signals, inferred preferences, mesh cache entries, and memory traces tagged `owner:<identity>`

## [0.4.6] - 2026-04-07

### Changed
- Mesh broadcast messages (gossip, departure, conflict) now publish to `amq.fanout` instead of the `node` topic exchange, ensuring delivery to all connected daemon queues without explicit routing key bindings
- Added `Transport::Exchanges::Fanout` wrapper for the built-in `amq.fanout` exchange with passive declaration
- Removed routing key from gossip queue binding (fanout exchanges ignore routing keys)

## [0.4.5] - 2026-03-31

### Added
- `observation` (0.55) and `llm_inference` (0.65) source confidence tiers in `PreferenceProfile::SOURCE_CONFIDENCE`
- Enables proper confidence layering for GAIA's calibration feedback loop

## [0.4.4] - 2026-03-31

### Added
- `PreferenceProfile.update_from_observation(owner_id:, signals:)`: accumulates interaction signals (channel, direct_address, content_type) per owner and infers preferences after 20 observations — CLI-heavy usage → `:concise` verbosity, high direct_address ratio → `:conversational` tone, mixed channels → `:adaptive` format (8 specs)
- `PreferenceProfile.observation_counts`: read accessor for accumulated observation count per owner
- `PreferenceProfile.inferred_preferences(owner_id)`: read accessor for inferred preference list per owner
- `PreferenceProfile.clear_observations`: test/reset helper to flush observation state

## [0.4.3] - 2026-03-30

### Added
- `GossipListener` subscription actor wires incoming gossip messages to `merge_gossip` runner (8 specs)
- `Helpers::PeerTable` with TTL expiry; `expire` results are now wired to `registry.unregister_agent` so timed-out peers are removed from the mesh (12 specs)
- `Transport::Messages::MeshConflict` published to `mesh.conflict` when split-brain detected: a remote peer claims agents whose `node` field matches the local node name (8 specs)
- Split-brain detection specs (4 examples) in `mesh_gossip_spec.rb`

### Changed
- Extracted `upsert_remote_peer` helper from `merge_gossip` to reduce cyclomatic complexity
- Added `parse_last_seen` helper to normalize string timestamps to `Time` objects during gossip merge
- Applied Copilot review suggestions: guard clauses, nil-safety, and minor style cleanups

## [0.4.2] - 2026-03-30

### Changed
- update to rubocop-legion 0.1.7, resolve all offenses

## [0.4.1] - 2026-03-26

### Changed
- Migrate PreferenceProfile from `Legion::Extensions::Memory::Runners::Traces` to `Legion::Extensions::Agentic::Memory::Trace::Runners::Traces`

## [0.4.0] - 2026-03-24

### Added
- Trust gating on preference query responder: refuses preferences to agents below TRUST_CONSIDER_THRESHOLD (0.3)
- `PreferenceProfile.for_agent(agent_id:)`: universal entry point, checks mesh cache then falls back to local resolve
- Mesh-received preference caching: `store_mesh_profile`, `cached_mesh_profile`, `clear_mesh_cache` with configurable TTL (default 1 hour)
- Personality compatibility scoring via lex-agentic-self when available (graceful degradation when not loaded)
- `handle_preference_response` now caches received profiles for future `for_agent` lookups
- `dispatch_preference_message` forwards `responding_agent_id` for correct cache keying

## [0.3.4] - 2026-03-24

### Fixed
- `Preference#queue_name` and `#bind_routing_key` now use symbol keys (`Legion::Settings[:client][:name]`) instead of string keys, fixing a `NoMethodError: undefined method '[]' for nil` crash that prevented `PreferenceListener` from starting on every boot (fixes #2)
- Fixed `preference_spec.rb` stub to use symbol keys matching production `Legion::Settings` behavior

## [0.3.3] - 2026-03-24

### Fixed
- `Runners::Preferences` now includes `Helpers::Lex` so instance methods are available as module methods (fixes `undefined method 'expire_pending_requests'` from PendingExpiry actor)
- `log_debug` in Preferences uses tagged `log` helper instead of bare `Legion::Logging`

## [0.3.2] - 2026-03-24

### Added
- `Registry#route_message` now accepts `hops: 0` keyword parameter
- Enforce `MAX_HOPS` (3) in `route_message`: messages with `hops >= MAX_HOPS` are rejected immediately with `delivered_to: []` and `rejected: :max_hops_exceeded`
- `hops` field stored on forwarded messages for downstream hop tracking
- 5 new specs for hop-count enforcement in `registry_spec.rb`
- `spec/legion/extensions/mesh/transport/queues/gossip_spec.rb` with 3 examples covering queue name, exchange, and routing key
- `.rubocop.yml`: `Metrics/ParameterLists` now sets `CountKeywordArgs: false`; removed 3 now-redundant inline disable comments from delegation, mesh, and task_request runners

## [0.3.1] - 2026-03-22

### Changed
- Add legion-cache, legion-crypt, legion-data, legion-json, legion-logging, legion-settings, legion-transport as runtime dependencies
- Replace direct Legion::Logging calls with injected log helper in runners/mesh.rb, runners/task_request.rb, runners/delegation.rb
- Update spec_helper with real sub-gem helper stubs

## [0.3.0] - 2026-03-22

### Added
- `Runners::TaskRequest`: RPC-style task delegation combining capability discovery, delegation tracking, and PendingRequests async callback
- `request_task`: send task to agent by ID or capability with timeout
- `handle_task_reply`: resolve pending task request when reply arrives
- `pending_task_stats` and `expire_pending_tasks`: monitoring and cleanup
- Client now includes Delegation and TaskRequest runners

## [0.2.5] - 2026-03-20

### Added
- `Registry#all_agents` returns all agent records as an array
- `source`, `node`, `generation` fields on registered agents
- `heartbeat` now increments `generation` counter
- `Runners::Mesh#publish_gossip` — broadcasts peer table to node exchange every 15 seconds
- `Runners::Mesh#merge_gossip` — integrates incoming gossip with generation-based conflict resolution
- `Transport::Messages::Gossip` — AMQP message for peer table broadcast (routing key: `mesh.gossip`)
- `Transport::Queues::Gossip` — queue binding for gossip messages
- `Actor::Gossip` — periodic actor (15s) that calls `publish_gossip`

## [0.2.4] - 2026-03-20

### Added
- `Helpers::Delegation` class for in-memory delegation chain tracking with consent non-escalation, max depth (3), and cascade revocation
- `Runners::Delegation` with delegate, complete_delegation, revoke_delegation, delegation_chain, agent_delegations, and delegation_stats methods
- `Helpers::PeerVerify` module with Ed25519 sign_message, verify_message, and per-peer rate limiting for cross-org diplomacy
- `ed25519` (~> 1.3) and `base64` gem dependencies

## [0.2.3] - 2026-03-18

### Added
- `Registry#expire_silent_agents(timeout:)` marks agents as `:offline` when `last_seen` exceeds `MESH_SILENCE_TIMEOUT` (30s default)
- `Runners::Mesh#expire_silent_agents` runner method wrapping registry expiry
- `Actor::SilenceWatchdog` periodic actor (15s) enforces `MESH_SILENCE_TIMEOUT` — agents that miss heartbeats are marked offline
- 12 new specs: 5 for registry expiry, 6 for actor, 1 for runner

## [0.2.2] - 2026-03-18

### Added
- `Transport::Messages::MeshDeparture` publishes departure signal to `node` exchange on `mesh.departure` routing key
- `Runners::Mesh#unregister` now emits mesh departure signal with agent_id and capabilities when agent leaves
- Departure spec with 7 examples for message class

### Fixed
- Transport message spec guards now use per-constant `unless defined?` to prevent load-order pollution between Agent/Node exchange stubs

## [0.2.1] - 2026-03-18

### Added
- `Actor::PreferenceListener` subscription actor wires AMQP messages to preference runner dispatch
- `Actor::PendingExpiry` periodic actor (30s) cleans up TTL-expired pending requests
- `Transport::Queues::Preference` per-agent preference queue (`agent.<id>.preferences`)
- `Runners::Preferences#dispatch_preference_message` routes by message type to query/response handlers
- Auto-reply: `dispatch_preference_message` publishes `PreferenceResponse` back to requester on query

### Changed
- Preference routing keys now use `agent.<id>.preferences` suffix to avoid collision with GAIA inbound queue
- `reply_to` field uses `.preferences` suffix for correct response routing

## [0.2.0] - 2026-03-17

### Added
- `Runners::Preferences` with async cross-agent preference query RPC
  - `query_preferences(target_agent_id:)` — publish query to agent exchange, return defaults immediately, callback when response arrives
  - `handle_preference_query` — respond to incoming preference queries with local profile
  - `handle_preference_response` — resolve pending request callback on response
  - `expire_pending_requests` — cleanup TTL-expired pending requests
- `Helpers::PendingRequests` thread-safe tracker with correlation_id callbacks and TTL expiration
- Transport layer: `PreferenceQuery` and `PreferenceResponse` messages via agent exchange
- Standalone `Client` class includes both `Mesh` and `Preferences` runners

## [0.1.1] - 2026-03-15

### Added
- PreferenceProfile helper: domain-agnostic preference resolution from multiple sources
- `preference_instructions`: translates profile to natural language system prompt text
- `store_preference` / `clear_preferences`: lex-memory backed preference persistence
- `spec/legion/extensions/mesh/actors/heartbeat_spec.rb` (8 examples) — tests for the Heartbeat actor (Every 10s)

## [0.1.0] - 2026-03-13

### Added
- Initial release
