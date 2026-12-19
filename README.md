# lex-mesh

Agent-to-agent mesh communication for brain-modeled agentic AI. Provides agent registration, capability discovery, heartbeat monitoring, and message routing with unicast, multicast, and broadcast patterns.

## Overview

`lex-mesh` implements the communication layer between agents in a swarm or multi-agent system. Agents register themselves with their capabilities, send and receive messages via routing patterns, and maintain presence via heartbeats.

## Message Routing Patterns

| Pattern | Description |
|---------|-------------|
| `unicast` | Direct message to a specific agent |
| `multicast` | Message to all agents with a given capability |
| `broadcast` | Message to all registered agents |

## Supported Protocols

`grpc`, `websocket`, `rest`

## Installation

Add to your Gemfile:

```ruby
gem 'lex-mesh'
```

## Usage

### Registering Agents

```ruby
require 'legion/extensions/mesh'

Legion::Extensions::Mesh::Runners::Mesh.register(
  agent_id: "agent-42",
  capabilities: [:code_review, :test_generation],
  endpoint: "http://agent-42.internal:9000"
)
# => { registered: true, agent_id: "agent-42" }
```

### Heartbeats

```ruby
# Keep agent marked as online
Legion::Extensions::Mesh::Runners::Mesh.heartbeat(agent_id: "agent-42")
# => { alive: true }
```

### Sending Messages

```ruby
# Unicast to specific agent
Legion::Extensions::Mesh::Runners::Mesh.send_message(
  from: "agent-1",
  to: "agent-42",
  pattern: :unicast,
  payload: { task: "review PR #123" }
)
# => { sent: true, delivered_to: ["agent-42"], count: 1 }

# Multicast to all agents with a capability
Legion::Extensions::Mesh::Runners::Mesh.send_message(
  from: "agent-1",
  capability: :code_review,
  pattern: :multicast,
  payload: { task: "review PR #123" }
)

# Broadcast to all registered agents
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
# => { agents: ["agent-42", "agent-7"], count: 2 }

# Mesh status
Legion::Extensions::Mesh::Runners::Mesh.mesh_status
# => { total: 5, online: 4, message_count: 23 }
```

### Unregistering

```ruby
Legion::Extensions::Mesh::Runners::Mesh.unregister(agent_id: "agent-42")
# => { unregistered: true }
```

When an agent unregisters, a departure signal is published to the `node` exchange (routing key `mesh.departure`). Downstream consumers such as `lex-apollo` can use this to detect knowledge vulnerability when sole capability experts leave.

### Preference Exchange

Agents can query a peer's communication preferences over AMQP. Queries return defaults immediately. A matching response can populate a short-lived peer cache. Replies from this agent contain public defaults only. Agent IDs never select a human's local profile.

```ruby
require 'legion/extensions/mesh/client'

client = Legion::Extensions::Mesh::Client.new
reply = client.query_preferences(target_agent_id: "agent-42")
reply[:source] # => :pending with connected transport, :local_default when offline
```

The host supplies the active queue identity as `extensions.mesh.client_name` at startup and on identity changes.
The runner uses this value for requests and replies. A standalone client without that identity or a connected
transport returns the public defaults and sends no peer messages.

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
tenant-scoped exchange and route. Both directions require the original route
token. GAIA checks the authenticated identity, routing time and reply destination.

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
Revoking a session prevents stale callbacks from reaching its replacement.

## Actors

| Actor | Interval | What It Does |
|-------|----------|--------------|
| `Heartbeat` | Every 10s | Broadcasts this agent's heartbeat to keep presence alive |
| `SilenceWatchdog` | Every 15s | Marks agents as `:offline` when last heartbeat exceeds `MESH_SILENCE_TIMEOUT` (30s) |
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

## License

MIT
