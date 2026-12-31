# lex-mesh

Agent-to-agent mesh communication for brain-modeled agentic AI. Provides agent registration, capability discovery, heartbeat monitoring, and message routing with unicast, multicast, and broadcast patterns.

## Overview

`lex-mesh` implements the communication layer between agents in a swarm or multi-agent system. Agents register themselves with their capabilities, send and receive messages via routing patterns, and maintain presence via heartbeats.

## Message Routing Patterns

| Pattern | Description |
|---------|-------------|
| `unicast` | Direct message to a specific agent |
| `multicast` | Message to all agents with a given capability |
| `broadcast` | Message to all currently live agents |

## Supported Protocols

`grpc`, `websocket`, `rest`

## Installation

Add to your Gemfile:

```ruby
gem 'lex-mesh'
```

## Usage

Hosted runners declare their operations through LegionIO's native definition DSL.
Runner results include `success:` alongside their existing fields. Standalone clients
retain the same keyword inputs and do not require the host to load the DSL.
`publish_gossip` returns `success: false` with `:no_transport` or `:publish_failed`
when submission is unavailable or rejected. Its existing `peers_broadcast` field
counts peers selected for the attempt; it does not confirm receipt.

### Registering Agents

```ruby
require 'legion/extensions/mesh'

Legion::Extensions::Mesh::Runners::Mesh.register(
  agent_id: "agent-42",
  capabilities: [:code_review, :test_generation],
  endpoint: "http://agent-42.internal:9000"
)
# => { success: true, registered: true, agent_id: "agent-42" }
```

### Heartbeats

The startup heartbeat registers `extensions.mesh.client_name` if it is absent
from the registry. The same identity names the preference queue, sets the
sender field of outgoing gossip and identifies returning local registrations.
Set `extensions.mesh.capabilities` to an array of capability names to advertise on
first registration. The default is empty. Later heartbeats retain the registered
capabilities and endpoint. Unknown peers must register or arrive through gossip.

Gossip forwards up to `gossip.max_peers_per_message` registrations. A returned copy of a known local record
with the same owner and an equal or older generation is ignored. This also
applies to copies last seen before the local node restarted. These copies never
refresh local liveness. A conflicting owner, an unknown agent claiming the local
node, or an unexplained newer generation still raises a conflict.

```ruby
# Keep agent marked as online
Legion::Extensions::Mesh::Runners::Mesh.heartbeat(agent_id: "agent-42")
# => { success: true, alive: true }
```

### Capability checks during goal selection

The hosted gossip listener, heartbeat and discovery runner share
`Legion::Extensions::Mesh::Helpers::Registry.instance`. Standalone
`Legion::Extensions::Mesh::Client` instances keep their own registries.
Each newer gossip generation replaces the earlier capability set. Omitting
the list withdraws all previous advertisements, even for an online peer.
Local heartbeats retain the registered capabilities. Offline peers and stale
or missing heartbeats cannot supply a planning signal.

The default `extensions.mesh.goal_providers` list is empty. To let one
local agent consider one advertised capability, configure a rule with
the exact local requester, capability, remote node and remote agent ID.

```json
{
  "extensions": {
    "mesh": {
      "client_name": "workstation",
      "goal_providers": [
        { "requester": "local-agent", "capability": "comparison", "node": "team-node", "agent_id": "reviewer" }
      ]
    }
  }
}
```

```ruby
Legion::Extensions::Mesh::Helpers::Registry.instance.goal_capability(
  requester: 'local-agent', capability: 'comparison'
)
# => { available: true, generation: 3 }
```

A missing rule, absent peer or lapsed heartbeat gives `{ available: false }`.
This local read sends no data, requests no work and grants no authority.
An advertisement cannot prove that a check succeeded or that a person
prefers the method.

Use `Legion::Extensions::Mesh::Helpers::Registry.instance.goal_departure(requester:, capability:)` to check a
recent loss against the same rule. This read returns `nil` unless the local
client observed exactly one matching provider leave and has no live approved
alternative. A matching result is a frozen hash containing `version`,
`transition_id`, `agent_id`, `node`, `generation`, `reason` and the requested
`capability`. Recheck it before acting. Rejoining withdraws the warning.
The result can prompt an alternative check and grants no credit.

### Sending Messages

Pass `hops:` when forwarding a message. Mesh rejects messages at or above
`routing.max_hops` with `sent: false` and `error: :max_hops_exceeded`.
All patterns exclude offline and expired recipients. When none remain, the result is
`{ success: false, sent: false, error: :no_live_recipient, delivered_to: [], count: 0 }`.
Rejected messages never enter the local history.

The registry records local routing decisions. A positive `sent` means that the registry
selected at least one live target at that instant. It does not confirm network delivery,
worker acceptance or task completion. A successful task request is pending until a
matching reply or its deadline. A registered offline recipient cannot silently route
to another agent through a same-named capability.

For a task, `to:` selects an exact registered ID first. Otherwise Mesh selects
a live agent advertising that capability. If the agent withdraws the capability
before the local routing decision, Mesh returns `:no_live_recipient` and releases
the pending request and delegation. Directly addressed agents need no advertisement.

```ruby
# Unicast to specific agent
Legion::Extensions::Mesh::Runners::Mesh.send_message(
  from: "agent-1",
  to: "agent-42",
  pattern: :unicast,
  payload: { task: "review PR #123" }
)
# => { success: true, sent: true, delivered_to: ["agent-42"], count: 1 }

# Multicast to all agents with a capability
Legion::Extensions::Mesh::Runners::Mesh.send_message(
  from: "agent-1",
  capability: :code_review,
  pattern: :multicast,
  payload: { task: "review PR #123" }
)

# Broadcast to live agents
Legion::Extensions::Mesh::Runners::Mesh.send_message(
  from: "coordinator",
  pattern: :broadcast,
  payload: { announcement: "swarm starting" }
)
```

### Discovery

```ruby
# Find all agents with a capability
Legion::Extensions::Mesh::Runners::Mesh.find_agents(capability: :code_review)
# => { success: true, agents: ["agent-42", "agent-7"], count: 2 }

# List live agents explicitly. A nil capability alone matches nobody.
Legion::Extensions::Mesh::Runners::Mesh.find_agents(list: true)

# The hosted agent card reads the same registry, with distinct capability names.
Legion::Extensions::Mesh::Helpers::Registry.instance.live_capabilities

# Mesh status
Legion::Extensions::Mesh::Runners::Mesh.mesh_status
# => { success: true, total: 5, online: 4, message_count: 23 }
```

### Unregistering

```ruby
Legion::Extensions::Mesh::Runners::Mesh.unregister(agent_id: "agent-42")
# => { success: true, unregistered: true }
```

Mesh marks a silent peer offline. It publishes `mesh.departure` on
`amq.fanout` when an agent unregisters or a previously live peer expires
under `gossip.peer_ttl`. Each observer attempts publication once per removed
generation when connected. Version 1 retains `agent_id`, `capabilities` and
`departed_at` and adds `version`, `node`, `generation`, `transition_id` and
`reason` (`unregistered` or `expired`). Observers can correlate the same
registration and generation by transition ID.

The registry retains up to `gossip.max_peers_per_message` recent removals
in memory for at most `gossip.peer_ttl` seconds. A new heartbeat generation
or a newer registration after a daemon restart replaces this record. An
incoming departure notice cannot establish local evidence for planning.

### Preference Exchange

Agents can query a peer's communication preferences over AMQP. Queries return defaults immediately. A matching response can populate a short-lived peer cache. Replies from this agent contain public defaults only. Agent IDs never select a human's local profile.

```ruby
require 'legion/extensions/mesh'

reply = Legion::Extensions::Mesh::Runners::Preferences.query_preferences(target_agent_id: "agent-42")
reply[:source] # => :pending for a configured peer query, :local_default when unavailable
```

A host with `Legion::Identity::Resolver.sync_mesh_client!` supplies
`extensions.mesh.client_name` from the active `client.name`. For standalone
clients or older hosts such as LegionIO 1.9.52, configure
`extensions.mesh.client_name` explicitly before starting Mesh. Restart the
listener after changing an established queue's identity.

The exclusive preference queue binds to the `agent` exchange with the exact
key `agent.<client_name>.preferences`. Without an identity or transport, Mesh
returns public defaults and publishes nothing. A rejected publication also
returns defaults and releases the pending callback. An accepted request still
needs a matching peer reply before its deadline. Hosted senders, the listener
and the expiry job share pending callbacks for the configured node. The first
listener keeps registrations made during startup. Pooled listeners for the same
node retain the same callbacks. Changing the node or cancelling its last attached
listener retires them. Cancelling one worker leaves other attached workers and
their pending requests intact. Callbacks
stay in memory and run once after the matching profile is cached. Each standalone
`Legion::Extensions::Mesh::Client` owns its own pending requests, so direct
callers must dispatch the reply to the same client.

When available, the optional Social trust runner checks its shared observations
before answering. A failed lookup or a score below the threshold denies the
request. A genuinely unknown requester can receive public defaults.

### Local communication preferences

Pass the authenticated human's ID and the stable local agent ID. A human can set a default directly, without first receiving a response or accumulating a minimum number of interactions.

```ruby
require 'legion/extensions/mesh/helpers/preference_profile'

Legion::Extensions::Mesh::Helpers::PreferenceProfile.store_preference(
  owner_id: "human-1", agent_id: "agent-42", domain: :verbosity, value: :concise, evidence_id: "exchange-1"
)
Legion::Extensions::Mesh::Helpers::PreferenceProfile.effective_preferences(owner_id: "human-1", agent_id: "agent-42")
Legion::Extensions::Mesh::Helpers::PreferenceProfile.clear_preferences!(owner_id: "human-1", agent_id: "agent-42", source: :explicit)
```

The supported domains are `verbosity`, `tone`, `format`, and `technical_depth`. `normalize_preference` validates typed values without storage. `effective_preferences` returns one value and its source trace per domain. Explicit choices outrank inferences. A later explicit value replaces the earlier choice in the resolved profile. Clearing one source leaves the others available.

Private reads and writes require the scoped memory runner with explicit `identity:` and `agent_id:` parameters and a working local store. When GAIA provides a stable `agent_id`, callers may omit it. Missing scope or unsupported memory leaves reads at defaults and returns a failure reason for writes. Peer profiles never enter this history.

GAIA is optional. When a host loads `Legion::Gaia::BondRegistry`, use `legion-gaia` 0.12.0 or later.
A registry without `blocked?(identity:)` cannot verify a relationship's lifecycle state.
Mesh refuses private reads and writes on those hosts and still permits scoped erasure.

`update_from_observation` accepts a typed `preference` with `domain`, `value`, and `source` from a trusted caller. Channel choice, message length, and direct address alone never set a preference. Contact counters retain a bounded set of recent event fingerprints and no message text.

### Resolving preferences for one turn

`Legion::Extensions::Mesh::Helpers::PreferenceProfile.for_turn(seeds:, entries:, recall:, owner_id: nil)` works on data already scoped by the host to one person, agent, project and task. Pass prior local preferences as `seeds`, then human changes and withdrawals in order of increasing specificity as `entries`. A temporary exception changes only this result. The method performs no storage or network operations.

The result contains `preferences` by domain and the remaining `recall` data. Evidence joins a typed setting only through a shared source or explicit fact reference in that domain. A matching topic alone carries no authority. Unrelated free text stays in the data channel. Private records and profiles with learned sources cannot enter the peer cache.

## Operation logs

Use debug logs to inspect actor intervals, routing inputs, trust decisions and
preference counts. Info events include elapsed milliseconds for local routes,
task replies, delegations, preference selection and GAIA delivery. For a
private GAIA frame, `action=gaia_publish` reports the transport result and
`action=gaia_deliver` reports the receiving bridge's decision. A successful
publication alone does not establish delivery. Warnings identify rejected
routes, unavailable listeners and failed submissions.

## Deployment settings

Configure Mesh under `extensions.mesh`. Move any existing `mesh.gossip`,
`mesh.delegation` and `mesh.trusted_peers` keys under that namespace.
Standalone clients and helpers register the same defaults as hosted runners
with `legion-settings` before discovery. Partial overrides survive reloads
and leave sibling extensions unchanged. This example shortens peer lookups
while retaining the other defaults.

```json
{
  "extensions": {
    "mesh": {
      "client_name": "worker-a",
      "preferences": {
        "lookup_ttl": 300,
        "defaults": { "tone": "formal" },
        "source_confidence": { "observation": 0.5 }
      },
      "intervals": { "pending_expiry": 10 },
      "gaia_router": { "max_pending": 32 }
    }
  }
}
```

| Key below `extensions.mesh` | Default | Behavior |
|---|---|---|
| `client_name` | `nil` | Local identity for heartbeat, gossip and the preference queue. |
| `capabilities` | `[]` | Capability names to advertise on initial local registration. |
| `goal_providers` | `[]` | Allow a local requester to consider a specific remote capability during goal selection. |
| `silence_timeout` | 30 seconds | The watchdog marks an agent offline when its last heartbeat is older than this limit. |
| `routing.max_hops` | 3 | Rejects messages with this many hops or more. Zero blocks new messages and task requests. |
| `routing.message_history_limit` | 1,000 | Keeps this many recent messages. Zero disables history. A lower limit trims history on the next read or delivery. |
| `task_request.timeout` | 30 seconds | Applies to new tasks. An explicit `timeout:` takes precedence. Zero makes the request expire immediately. |
| `gossip.max_peers_per_message` | 100 | Maximum number of registrations in a peer snapshot. |
| `gossip.peer_ttl` | 60 seconds | Removes remote peers older than the current lifetime when publishing gossip. |
| `delegation.max_depth`, `delegation.max_active_per_agent` | 3, 10 | Limits for delegation and task requests. Zero prevents new admissions. |
| `trusted_peers` | `[]` | Peer records with `org_id`, `public_key` and optional `rate_limit` for signed peer messages. |
| `peer_rate_limit` | 100 | Messages per window for a peer without a specific limit. |
| `peer_rate_window` | 60 seconds | Time before a peer’s message counter resets. |
| `preferences.query_ttl` | 5 seconds | A pending request keeps its deadline from registration. An explicit `ttl:` applies to that request. |
| `preferences.cache_ttl` | 3,600 seconds | Limits storage of a sanitized peer response in the local cache or in memory. |
| `preferences.lookup_ttl` | 3,600 seconds | Limits the age of a usable response. The shorter of the storage and lookup lifetimes wins. A later increase cannot revive an expired response. |
| `preferences.max_tracked_owners` | 512 | Bounds each of the contact-counter and validated peer-response indexes. Valid range is 1–512. |
| `preferences.max_recent_events` | 64 | Protects an event against replay over the next 1–64 distinct events in its agent and owner scope. |
| `preferences.max_query_domains` | 16 | Inspects the first 1–16 requested domains before filtering them through the public field list. |
| `preferences.trust_threshold` | 0.3 | Minimum score for a known requester when the optional trust provider is available. |
| `gaia_router.max_pending` | 128 | Allows 1–128 outstanding single-use proofs per Lite receiver. A lower limit defers new admissions until slots are free. |
| `intervals.heartbeat`, `intervals.gossip`, `intervals.pending_expiry`, `intervals.silence_watchdog` | 10, 15, 30, 15 seconds | The host reads each interval when it creates the timer. Restart the actors to apply a new interval. |

Timer intervals, the peer rate window, preference lifetimes and preference
capacities use positive whole numbers. Hop counts, history limits and peer
rate limits accept nonnegative integers. The silence timeout, gossip lifetime
and task timeout accept finite nonnegative seconds. A score must be finite,
greater than zero and at most one. Invalid policy raises `ArgumentError`.
A shorter event window applies to new admissions. Mesh retains only bounded
fingerprints for earlier replay checks, including after a counter is evicted.
Erasure clears the corresponding owner's fingerprints.

`preferences.defaults` is public. Its four typed values default to `verbosity: normal`,
`tone: professional`, `format: structured` and `technical_depth: moderate`. Private
overrides and free text cannot become peer defaults. The default
`preferences.source_confidence` weights are `explicit: 1.0`, `preference_learning: 0.75`,
`llm_inference: 0.65`, `observation: 0.55` and `personality: 0.4`. Explicit choices
must outrank every inferred source. The defaults marker has no evidentiary weight.

## GAIA frame routing

GAIA attaches its bridge before the host loads Mesh. The bridge supplies the role,
worker ID or worker allowlist and the callback for the current boot. A normal Mesh
host without an attachment starts neither frame consumer.

| GAIA role | Literal subscription | Exchange | Queue and routing key |
|---|---|---|---|
| Agent with a configured worker ID | `Legion::Extensions::Mesh::Actor::GaiaInbound` | `agent` | `agent.<worker_id>` |
| Router | `Legion::Extensions::Mesh::Actor::GaiaOutbound` | `gaia` | `gaia.outbound` |

Both subscriptions select `receive` directly. Mesh passes a verified frame to
the active GAIA bridge without generating a task or relationship. The receiver
functions are excluded from HTTP and MCP. The scheduler can allocate additional
workers to other Mesh subscriptions without duplicating a GAIA receiver.

### Optional Teams delivery receipts

Both GAIA bridges opt in with `delivery_receipts: true` when attaching.
For eligible personal Teams replies, the router supplies a deadline and the
worker requests a receipt by returning a matching binding digest. They use
the optional `teams_delivery_v1` metadata entry on ordinary frames. Other
conversations and older callers can omit it.

After the channel returns a message ID, the router can publish one typed
receipt on the existing `agent.<worker_id>` route. Its body carries only
`kind`, `id`, `worker_id`, `in_reply_to`, `binding`, `response_id` and
`expires_at`. Mesh routes it to `confirm_delivery` on the active worker.
The worker must match the durable pending reply and confirm the receipt
explicitly. A receipt never enters the conversation as input. Publication
alone grants no credit. An ambiguous channel send is terminal. A failed
receipt publication can retry against a confirmed send without sending
the reply again.

### Broker configuration

Upgrade router and worker together. The existing exchange names, keys and
frame fields are retained. A broker delivery now carries the signed frame
inside an authenticated, cluster-encrypted envelope. Unsigned and legacy
cleartext frames are refused. Configure the cluster secret and give the router
and each worker separate Ed25519 identities in the existing Legion Vault store.

Set these values under `extensions.mesh.gaia_router` on each participating host.

| Setting | Required value |
|---|---|
| `signing_key_id` | Local Vault key ID passed to `Legion::Crypt::Ed25519.load_private_key(agent_id:)`. Allow that host to read only its own signing key. |
| `router_fingerprint` | Lowercase SHA-256 hex digest of the router's raw 32-byte Ed25519 public key. |
| `worker_fingerprints` | Map from exact worker ID to its distinct public-key fingerprint, computed the same way. The router needs entries for each permitted worker. A worker needs its own entry. |

Keep private keys out of Mesh settings. The native key loader resolves a signing
ID below `crypt.ed25519.vault_key_prefix`. A missing or mismatched key prevents
publication. The signature covers the frame's exact bytes, sender role, worker,
tenant-scoped exchange and route. Ordinary input and output frames carry
the original route token. Receipts carry a binding digest instead. GAIA checks
the authenticated identity, routing time and reply destination.

Run one active router per tenant and reply address. Allow the router's receiving
connection to declare and delete the exclusive, temporary `gaia.outbound.owner`
queue as well as use `gaia.outbound`. The owner queue has no consumer, binding or
payload. A second router fails before consuming replies. Cancellation releases
ownership. If the channel fails before cleanup, RabbitMQ releases the queue
when that owning connection closes. Allow each worker to declare and bind
its exclusive queue on the live consumer connection. Existing tenant prefixes
apply to these resources.

Only an active sender with a reply path may publish. Mandatory routing and publisher
confirms report acceptance. No private frame enters a local spool. A receiving
bridge reports ingestion or delivery separately. The host retries transient adapter
failures under its bounded policy. Invalid or stale frames are rejected.

### Lite mode

Both endpoints must be attached to the same process. Each Lite message needs a
single-use authorization from the current local sender. Lite requires no signing
keys or Vault access. The framework owns acknowledgement and cancellation.
On LegionIO 1.9.61 and later, shutdown stops new callbacks and lets active
deliveries finish before the host closes each listener's channel. This also
applies to gossip and preference listeners. Every pooled GAIA worker closes
callback admission during shutdown, even if another worker claimed the role
or the opposite bridge was never attached. Older hosts retain direct Lite
consumer cancellation.
Revoking a session prevents stale callbacks from reaching its replacement.

## Actors

| Actor | Default interval | What It Does |
|-------|----------|--------------|
| `Heartbeat` | At startup, then every 10s | Registers this node locally and refreshes its liveness. Gossip broadcasts the peer list. |
| `SilenceWatchdog` | Every 15s | Marks agents as `:offline` when the last heartbeat is older than `silence_timeout` |
| `Gossip` | Every 15s | Publishes peer snapshots through Core Runner using its `function` accessor |
| `GossipListener` | Subscription | Merges incoming peer snapshots |
| `PreferenceListener` | Subscription | Dispatches incoming preference queries and responses |
| `PendingExpiry` | Every 30s | Clears TTL-expired pending preference requests |

## Development

The standalone suite uses the real Legion transport, settings and cryptography
gems. Test doubles provide the host actor lifecycle and definition DSL. The
LegionIO host loads the actor bases and definition DSL before discovering
Mesh components in production.

```bash
bundle install
mkdir -p tmp
bundle exec rspec --format json --out tmp/rspec_results.json --format progress --out tmp/rspec_progress.txt
bundle exec rubocop
```

### Optional host integration check

In an application bundle that already includes LegionIO and this version of
Mesh, run the following from the Mesh checkout with that bundle active.

```bash
LEGION_MODE=lite LEGION_DNS_BOOTSTRAP=false bundle exec ruby spec/fixtures/gaia_delivery.rb
```

The hosted check uses the real extension loader and subscription pool. It
checks literal actor registration and private route exclusion, then runs the
same delivery, replay, channel recovery and shutdown cases as the standalone
suite. It uses only in-process transport.

Hosts with identity synchronization and the Lite subscription metadata fix
can also run a complete local heartbeat, gossip relay and preference round trip.

```bash
LEGION_MODE=lite LEGION_DNS_BOOTSTRAP=false bundle exec ruby spec/fixtures/mesh_delivery.rb
```

## License

MIT
