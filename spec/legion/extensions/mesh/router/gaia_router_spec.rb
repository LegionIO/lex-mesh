# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'legion/extensions/mesh/helpers/gaia_router'
require 'legion/extensions/mesh/runners/gaia_inbound'
require 'legion/extensions/mesh/runners/gaia_outbound'
require 'legion/extensions/mesh/actors/gaia_inbound'
require 'legion/extensions/mesh/actors/gaia_outbound'
require 'legion/extensions/mesh/transport/queues/gaia_inbound'
require 'legion/extensions/mesh/transport/queues/gaia_outbound'

RSpec.describe Legion::Extensions::Mesh::Helpers::GaiaRouter do
  let(:receiver) { double('GAIA bridge') }
  let(:input) do
    { id: 'message-1', channel_id: :cli, content: 'private request', principal_id: 'user-1', worker_id: 'worker-a',
      route_token: 'a' * 64, received_at: '2026-11-01T00:00:00Z', routed_at: '2026-11-01T00:00:01Z' }
  end
  let(:output) do
    { id: 'response-1', channel_id: :cli, content: 'private response', in_reply_to: 'message-1',
      metadata: { identity: 'user-1' }, worker_id: 'worker-a', route_token: 'a' * 64 }
  end
  let(:receipt) do
    { kind: 'teams_delivery_v1', id: output[:id], worker_id: 'worker-a', in_reply_to: input[:id],
      response_id: 'activity-1', binding: 'f' * 64, expires_at: Time.now.to_i + 60 }
  end
  let(:router) { described_class.attach(role: :router, receiver: receiver, allowed_worker_ids: ['worker-a']) }
  let(:agent) { described_class.attach(role: :agent, receiver: receiver, worker_id: 'worker-a') }

  let(:worker_key) { Legion::Crypt::Ed25519.generate_keypair }
  let(:router_key) { Legion::Crypt::Ed25519.generate_keypair }
  let(:broker_settings) do
    {
      signing_key_id:      'local-signer',
      router_fingerprint:  Digest::SHA256.hexdigest(router_key[:public_key]),
      worker_fingerprints: { 'worker-a': Digest::SHA256.hexdigest(worker_key[:public_key]) }
    }
  end

  around do |example|
    Legion::Settings.with_overlay({ extensions: { mesh: { gaia_router: broker_settings } } }) { example.run }
  end

  before do
    allow(Legion::Crypt::Ed25519).to receive(:load_private_key).with(agent_id: 'local-signer').and_return(worker_key[:private_key])
  end

  after do
    %i[router agent].each do |role|
      described_class.listener(role: role)&.cancel
      described_class.session(role: role)&.close!
    end
  end

  it 'delivers through both subscriptions using the standalone Lite transport' do
    env = { 'LEGION_MODE' => 'lite', 'LEGION_DNS_BOOTSTRAP' => 'false' }
    messages, status = Open3.capture2e(env, RbConfig.ruby, '-Ilib', 'spec/fixtures/gaia_standalone.rb')
    expect(status.success?).to be(true), messages
  end

  it 'applies the live host and runner switches even when a caller supplies other settings' do
    [{ enabled: false }, { workers: 0 }, { remote_invocable: false },
     { runners: { gaia_inbound: { enabled: false } } }, { runners: { gaia_inbound: { remote_invocable: false } } }].each do |options|
      Legion::Settings.with_overlay({ extensions: { mesh: options } }) do
        expect(described_class.enabled?(actor: :gaia_inbound, config: { enabled: true })).to be(false)
      end
    end
    expect(described_class.enabled?(actor: :gaia_inbound)).to be(true)
  end

  it 'accepts stable worker IDs only, without wildcard queue addressing or empty route segments' do
    ['worker-a', 'v2.agent:one', 'a_1'].each { |id| expect(described_class.valid_worker_id?(worker_id: id)).to be(true) }
    [nil, 1, '', '.worker', 'worker.', 'worker..a', '#', '*', 'agent.*', 'white space', 'a' * 129].each do |id|
      expect(described_class.valid_worker_id?(worker_id: id)).to be(false)
      expect { described_class.attach(role: :agent, worker_id: id, receiver: receiver) }.to raise_error(ArgumentError)
    end
    expect { described_class.attach(role: :router, receiver: receiver, allowed_worker_ids: ['*']) }.to raise_error(ArgumentError)
  end

  it 'keeps ownership distinct from a live transport connection and never fabricates an acknowledgement' do
    expect(router.active?).to be(true)
    expect(agent.active?).to be(true)
    expect(router.publish_input(frame: input, worker_id: 'worker-a')).to eq(success: false, reason: :no_transport)
    expect(agent.publish_output(frame: output)).to eq(success: false, reason: :no_transport)
    expect { described_class.attach(role: :agent, receiver: receiver, worker_id: 'worker-b') }.to raise_error(ArgumentError)
    expect(agent.close!).to be(true)
    other = described_class.attach(role: :agent, receiver: receiver, worker_id: 'worker-a')
    expect(agent.close!).to be(false)
    expect(other.active?).to be(true)
    expect(agent.publish_output(frame: output)).to eq(success: false, reason: :not_started)
  end

  it 'rejects wrong targets, mismatched workers, malformed frames and injected control options before publishing' do
    expect(Legion::Extensions::Mesh::Transport::Messages::GaiaInboundReceive).not_to receive(:new)
    expect(Legion::Extensions::Mesh::Transport::Messages::GaiaOutboundReceive).not_to receive(:new)
    expect(router.publish_input(frame: input, worker_id: 'worker-b')).to include(reason: :not_allowed)
    expect(router.publish_output(frame: output)).to include(reason: :not_allowed)
    expect(agent.publish_input(frame: input, worker_id: 'worker-a')).to include(reason: :not_allowed)
    expect(agent.publish_output(frame: output.merge(worker_id: 'worker-b'))).to include(reason: :invalid_frame)
    expect(agent.publish_output(frame: output.except(:in_reply_to))).to include(reason: :invalid_frame)
    [{ worker_id: 'worker-b' }, { route_token: '' }, { route_token: 'g' * 64 }, { 'worker_id' => 'worker-a' }, { content: nil },
     { routing_key: 'agent.other' }, { args: {} }, { function: 'stop' }, { runner_class: 'other' }, { task_id: 123 },
     { metadata: [] }, { device_context: 1 }, { channel_capabilities: 'all' }].each do |fields|
      expect(router.publish_input(frame: input.merge(fields), worker_id: 'worker-a')).to include(success: false, reason: :invalid_frame)
    end
  end

  it 'does not allow an HTTP, local runner or message payload to substitute for an active actor delivery' do
    [Legion::Extensions::Mesh::Runners::GaiaInbound, Legion::Extensions::Mesh::Runners::GaiaOutbound].each do |runner|
      expect(runner.public_instance_methods(false)).to eq([:receive])
      expect(runner.definition_for(:receive)).to include(remote_invocable: false, mcp_exposed: false)
      expect(runner.skip_routes).to eq([:receive])
      [nil, { session: :agent }, agent, router].each do |delivery|
        expect(runner.receive(payload: input, delivery: delivery, task_id: 1, function: 'stop')).to include(success: false, reason: :unauthorized)
      end
    end
  end

  it 'requires opt-in for receipt delivery, even for an otherwise valid worker and body' do
    expect(receiver).not_to receive(:ingest_from_payload)
    expect(receiver).not_to receive(:confirm_delivery)
    expect(router.publish_receipt(receipt: receipt, worker_id: 'worker-a', delivery_receipts: true)).to include(reason: :not_allowed)
    expect(router.publish_input(frame: receipt, worker_id: 'worker-a')).to include(reason: :invalid_frame)
    expect(agent.publish_output(frame: receipt)).to include(reason: :invalid_frame)
    delivery = Object.new
    actor = double('active listener', cancel: true)
    expect(described_class.claim(role: :agent, actor: actor, delivery: delivery)).to equal(agent)
    expect(agent.accept(payload: receipt, delivery: delivery, delivery_receipts: true)).to include(success: false)
  ensure
    described_class.release(role: :agent, actor: actor)
  end

  context 'with Teams delivery receipts enabled on both bridges' do
    let(:agent) { described_class.attach(role: :agent, receiver: receiver, worker_id: 'worker-a', delivery_receipts: true) }
    let(:router) { described_class.attach(role: :router, receiver: receiver, allowed_worker_ids: ['worker-a'], delivery_receipts: true) }
    let(:delivery) { Object.new }
    let(:listener) { double('active listener', ready?: true, cancel: true) }

    before do
      expect(agent.active?).to be(true)
      expect(router.active?).to be(true)
      expect(described_class.claim(role: :agent, actor: listener, delivery: delivery)).to equal(agent)
      expect(described_class.claim(role: :router, actor: listener, delivery: delivery)).to equal(router)
      expect(receiver).not_to receive(:ingest_from_payload)
      expect(receiver).not_to receive(:route_outbound)
    end

    after do
      described_class.release(role: :agent, actor: listener)
      described_class.release(role: :router, actor: listener)
    end

    it 'admits only exact, unexpired, typed receipts without input, authority or routing fields' do
      expect(described_class.valid_receipt?(payload: receipt)).to be(true)
      expect(described_class.valid_receipt?(payload: receipt.merge(response_id: 'a' * 256))).to be(true)
      expect(described_class.valid_frame?(role: :agent, payload: receipt)).to be(false)
      expect(described_class.valid_frame?(role: :router, payload: receipt)).to be(false)
      changes = [{ kind: 'other' }, { kind: :teams_delivery_v1 }, { binding: 'a' * 63 }, { binding: 'A' * 64 }, { binding: 1 },
                 { expires_at: Time.now.to_i }, { expires_at: receipt[:expires_at].to_s }, { expires_at: receipt[:expires_at].to_f },
                 { worker_id: 'a..b' }, { worker_id: '*' }, { id: 'a' * 513 }, { in_reply_to: :id }, { id: '' },
                 { response_id: 1 }, { response_id: 'a' * 257 }, { response_id: ' test' }, { response_id: "a\nb" },
                 { response_id: 'test ' }, { response_id: "\xff".b.force_encoding('UTF-8') },
                 { route_token: 'a' * 64 }, { metadata: {} }, { principal_id: 'p' }, { identity: 'p' }, { content: 'message' },
                 { channel_id: 'teams' }, { function: 'other' }, { 'id' => receipt[:id] }]
      invalid = [nil, [], {}, receipt.transform_keys(&:to_s), *receipt.keys.map { |key| receipt.except(key) }]
      invalid.concat(changes.map { |fields| receipt.merge(fields) }).each do |body|
        expect(described_class.valid_receipt?(payload: body)).to be(false)
        expect(router.publish_receipt(receipt: body, worker_id: 'worker-a')).to include(success: false, reason: :invalid_receipt)
        expect(agent.accept(payload: body, delivery: delivery)).to include(success: false)
      end
    end

    it 'enforces sender role, target, listener ownership and session lifetime' do
      expect(receiver).not_to receive(:confirm_delivery)
      expect(agent.publish_receipt(receipt: receipt, worker_id: 'worker-a')).to include(reason: :not_allowed)
      expect(router.publish_receipt(receipt: receipt, worker_id: 'worker-b')).to include(reason: :not_allowed)
      expect(router.publish_receipt(receipt: receipt.merge(worker_id: 'worker-b'), worker_id: 'worker-a')).to include(reason: :invalid_receipt)
      expect(agent.accept(payload: receipt.merge(worker_id: 'worker-b'), delivery: delivery)).to include(reason: :not_allowed)
      expect(router.accept(payload: receipt, delivery: delivery)).to include(reason: :not_allowed)
      expect(agent.accept(payload: receipt, delivery: Object.new)).to include(reason: :unauthorized)
      expect(Legion::Extensions::Mesh::Runners::GaiaInbound.receive(payload: receipt)).to include(reason: :unauthorized)
      agent.close!
      router.close!
      expect(agent.accept(payload: receipt, delivery: delivery)).to include(reason: :not_started)
      expect(router.publish_receipt(receipt: receipt, worker_id: 'worker-a')).to include(reason: :not_started)
    end

    it 'requires explicit durable confirmation for each receipt and exact duplicate' do
      refused = [nil, { success: true }, { confirmed: true }, { success: true, confirmed: false },
                 { success: true, confirmed: true, error: :unavailable }]
      accepted = { success: true, confirmed: true }
      expect(receiver).to receive(:confirm_delivery).with(payload: receipt, session: agent)
                                                    .and_return(*refused, accepted, accepted)
      refused.size.times { expect(agent.accept(payload: receipt, delivery: delivery)).to include(success: false) }
      2.times { expect(agent.accept(payload: receipt, delivery: delivery)).to eq(success: true) }
    end

    it 'uses the authenticated router to worker route and requires a confirmed publication' do
      allow(router).to receive_messages(transport_connected?: true, transport_lite_mode?: false)
      buffer = receipt[:response_id].dup
      allow(Legion::Crypt::Ed25519).to receive(:load_private_key) do
        buffer.replace('changed')
        router_key[:private_key]
      end
      exchange = double('agent exchange')
      allow(Legion::Transport::Exchanges::Agent).to receive(:cached_instance).and_return(exchange)
      allow(Legion::Crypt).to receive(:cs).and_return(SecureRandom.random_bytes(32))
      expect(Legion::Transport::Spool).not_to receive(:write)
      outcomes = [{ accepted: false, status: :unroutable }, { accepted: true, status: :accepted }]
      expect(Legion::Transport::Publisher).to receive(:publish).twice do |options|
        expect(options).to include(exchange: exchange, publisher_confirm: true, mandatory: true)
        expect(options[:envelope]).to include(content_encoding: 'encrypted/cs', routing_key: 'agent.worker-a', type: 'teams_delivery_v1')
        metadata = double('properties', content_type: 'application/json', content_encoding: 'encrypted/cs', headers: options[:envelope][:headers])
        body = Legion::Extensions::Mesh::Helpers::GaiaRouter::BrokerFrame.open(message: options[:payload], metadata: metadata, sender: :router, tenant_id: nil)
        expect(body).to eq(receipt)
        expect(options[:payload]).not_to include(receipt[:response_id], receipt[:binding])
        outcomes.shift
      end
      Legion::Settings.with_overlay({ crypt: { cs_encrypt_ready: true } }) do
        results = Array.new(2) do
          buffer.replace(receipt[:response_id])
          router.publish_receipt(receipt: receipt.merge(response_id: buffer), worker_id: 'worker-a', spool: true, routing_key: 'other')
        end
        expect(results).to eq([{ success: false, reason: :publish_failed }, { success: true }])
      end
    end

    it 'does not publish a receipt that expired while signing' do
      allow(router).to receive_messages(transport_connected?: true, transport_lite_mode?: false)
      allow(Legion::Crypt::Ed25519).to receive(:load_private_key) do
        allow(Time).to receive(:now).and_return(Time.at(receipt[:expires_at]))
        router_key[:private_key]
      end
      expect(Legion::Transport::Publisher).not_to receive(:publish)
      expect(router.publish_receipt(receipt: receipt, worker_id: 'worker-a')).to include(reason: :invalid_receipt)
      expect(agent.accept(payload: receipt, delivery: delivery)).to include(reason: :invalid_receipt)
    end
  end

  it 'does not create queues for a missing role, disabled actor or disconnected bridge' do
    expect(Legion::Transport::Connection).not_to receive(:channel)
    [Legion::Extensions::Mesh::Actor::GaiaInbound, Legion::Extensions::Mesh::Actor::GaiaOutbound].each do |klass|
      listener = klass.new
      expect(listener.enabled?).to be(false)
      listener.prepare
      listener.activate
      expect(listener.cancel).to be(true)
    end
  end

  it 'requires confirmed, routed broker publication, with no spool or caller-controlled routing options' do
    allow(router).to receive_messages(transport_connected?: true, transport_lite_mode?: false)
    allow(described_class).to receive(:listener).with(role: :router).and_return(double('active listener', ready?: true, cancel: true))
    allow(described_class).to receive(:listener).with(role: :agent).and_call_original
    allow(Legion::Crypt::Ed25519).to receive(:load_private_key).and_return(router_key[:private_key])
    exchange = double('agent exchange')
    allow(Legion::Transport::Exchanges::Agent).to receive(:cached_instance).and_return(exchange)
    allow(Legion::Crypt).to receive(:cs).and_return(SecureRandom.random_bytes(32))
    allow(Legion::Transport::Spool).to receive(:write).and_raise('private frames must not be spooled')
    allow(router.log).to receive(:warn)
    allow(router.log).to receive(:info)
    results = [{ accepted: false, status: :unroutable }, { accepted: false, status: :failed }, { accepted: true, status: :accepted }]
    expect(Legion::Transport::Publisher).to receive(:publish).exactly(3).times do |options|
      expect(options).to include(exchange: exchange, publisher_confirm: true, mandatory: true)
      expect(options[:envelope]).to include(content_encoding: 'encrypted/cs', routing_key: 'agent.worker-a', type: 'input_frame')
      expect(options[:envelope][:headers]).not_to have_key(:task_id)
      expect(options[:payload]).not_to include(input[:content], input[:route_token])
      metadata = Struct.new(:content_type, :content_encoding, :headers, keyword_init: true).new(
        content_type: 'application/json', content_encoding: 'encrypted/cs', headers: options[:envelope][:headers]
      )
      decoded = Legion::Extensions::Mesh::Helpers::GaiaRouter::BrokerFrame.open(message: options[:payload], metadata: metadata,
                                                                                sender: :router, tenant_id: nil)
      expect(decoded).to include(worker_id: 'worker-a', principal_id: 'user-1', content: input[:content])
      results.shift
    end
    Legion::Settings.with_overlay({ crypt: { cs_encrypt_ready: true } }) do
      outcomes = Array.new(3) { router.publish_input(frame: input, worker_id: 'worker-a', routing_key: 'untrusted', spool: true) }
      expect(outcomes.map { |row| row[:success] }).to eq([false, false, true])
      prefix = 'action=gaia_publish role=router target=agent'
      expect(router.log).to have_received(:warn).with(a_string_including("#{prefix} reason=publish_failed elapsed_ms=")).twice
      expect(router.log).to have_received(:info).with(a_string_including("#{prefix} status=accepted elapsed_ms=")).once
    end
  end

  it 'does not sign or publish while the source actor is absent' do
    allow(router).to receive_messages(transport_connected?: true, transport_lite_mode?: false)
    expect(Legion::Crypt::Ed25519).not_to receive(:load_private_key)
    expect(router.publish_input(frame: input, worker_id: 'worker-a')).to include(success: false, reason: :no_transport)
  end

  it 'does not publish for a bridge that closed while its signing key was retrieved' do
    allow(router).to receive_messages(transport_connected?: true, transport_lite_mode?: false)
    allow(described_class).to receive(:listener).with(role: :router).and_return(double('active listener', ready?: true, cancel: true))
    allow(described_class).to receive(:listener).with(role: :agent).and_call_original
    allow(Legion::Crypt::Ed25519).to receive(:load_private_key) do
      router.close!
      router_key[:private_key]
    end
    expect(Legion::Transport::Publisher).not_to receive(:publish)
    expect(router.publish_input(frame: input, worker_id: 'worker-a')).to include(success: false, reason: :not_started)
  end

  it 'requires distinct public keys for router and workers and rejects an incorrect local signing identity' do
    signer = Legion::Extensions::Mesh::Helpers::GaiaRouter::BrokerFrame
    expect(signer.sign(frame: input, sender: :router)).to be_nil
    duplicate = broker_settings[:worker_fingerprints].merge('worker-b': broker_settings[:worker_fingerprints][:'worker-a'])
    Legion::Settings.with_overlay({ extensions: { mesh: { gaia_router: { worker_fingerprints: duplicate } } } }) do
      expect(signer.configured?(worker_id: 'worker-a')).to be(false)
    end
  end

  it 'declares and binds the live exclusive queue on the same dedicated channel as the worker consumer' do
    dead_letters = double('DLX channel', exchange_declare_without_recording_topology: true, queue_declare_without_recording_topology: true,
                                          queue_bind: true, queue_bind_without_recording_topology: true, open?: true, close: true)
    connection = double('receiving connection', open?: true, create_channel: dead_letters, topology_registry: Bunny::TopologyRegistry.new)
    owner = double('declaration owner', connection: connection, queues: {}, exchanges: {})
    connection.instance_variable_set(:@legion_binding_channel, owner)
    allow(dead_letters).to receive(:connection).and_return(connection)
    channel = double('receiving channel', connection: connection, open?: true, active: true, register_queue: true, deregister_queue: true,
                                         record_queue: true, register_exchange: true, record_exchange: true, prefetch: true, basic_cancel: true,
                                         exchange_declare: true, close: true)
    expect(Legion::Transport::Connection).not_to receive(:channel)
    expect(channel).to receive(:queue_declare).with('agent.worker-a', hash_including(exclusive: true, auto_delete: true))
                                              .at_least(:once).and_return(double('declared', queue: 'agent.worker-a'))
    expect(channel).to receive(:queue_bind).with('agent.worker-a', 'agent', hash_including(routing_key: 'agent.worker-a')).ordered
    expect(channel).to receive(:basic_consume_with).once.ordered
    listener = Legion::Extensions::Mesh::Actor::GaiaInbound.allocate
    allow(listener).to receive_messages(transport_connected?: true, transport_lite_mode?: false, create_dedicated_channel: channel)
    expect(agent.active?).to be(true)
    listener.send(:initialize)
    listener.prepare
    listener.activate
    expect(listener.ready?).to be(true)
  end

  it 'does not acquire a broker connection when signer configuration is missing' do
    expect(router.active?).to be(true)
    expect(Legion::Transport::Connection).not_to receive(:channel)
    expect(Legion::Transport::Connection).not_to receive(:session)
    listener = Legion::Extensions::Mesh::Actor::GaiaOutbound.allocate
    allow(listener).to receive_messages(transport_connected?: true, transport_lite_mode?: false)
    Legion::Settings.with_overlay({ extensions: { mesh: { gaia_router: { signing_key_id: nil } } } }) do
      listener.send(:initialize)
      listener.prepare
      listener.activate
      expect(listener.ready?).to be(false)
      expect(described_class.listener(role: :router)).to be_nil
    end
  end

  it 'uses one tenant-scoped classic ownership queue with no consumers or dead letter setup' do
    channel = double('owner channel', register_queue: true, record_queue: true)
    expect(channel).to receive(:queue_declare) do |name, options|
      expect(name).to eq('t.tenant-one.gaia.outbound.owner')
      expect(options).to include(exclusive: true, auto_delete: true, durable: false)
      expect(options[:arguments]).to eq('x-queue-type': 'classic')
      double('declared', queue: name)
    end
    Legion::Settings.with_overlay({ transport: { tenant_topology: { enabled: true } } }) do
      Legion::Extensions::Mesh::Transport::GaiaRouterOwner.new(channel: channel, tenant_id: 'tenant-one')
    end
  end

  context 'with a native broker subscription' do
    let(:actor) { Legion::Extensions::Mesh::Actor::GaiaOutbound.allocate }
    let(:connection) { double('receiving connection') }
    let(:channel) { double('dedicated channel', connection: connection, open?: true, active: true, prefetch: true, basic_cancel: true, close: true) }
    let(:owner_channel) { double('ownership channel', connection: connection, open?: true, close: true) }
    let(:queue) { double('outbound queue', name: 'gaia.outbound', tenant_id: nil, channel: channel, bind: true, subscribe_with: true) }
    let(:owner) { double('router owner', channel: owner_channel, delete: true) }
    let(:exchange) { double('gaia exchange') }
    let(:info) { Struct.new(:routing_key, :exchange, keyword_init: true).new(routing_key: 'gaia.outbound', exchange: 'gaia') }
    let(:signed_frame) { Legion::Extensions::Mesh::Helpers::GaiaRouter::BrokerFrame.sign(frame: output, sender: :agent) }
    let(:encrypted) { Legion::Crypt.encrypt(Legion::JSON.dump(signed_frame)) }
    let(:headers) { { iv: encrypted[:iv], worker_id: 'untrusted', function: 'stop', task_id: 1 } }
    let(:metadata) do
      double('properties', content_type: 'application/json', content_encoding: 'encrypted/cs', headers: headers, message_id: 'response-1',
                           correlation_id: nil)
    end

    before do
      allow(Legion::Crypt).to receive(:cs).and_return(SecureRandom.random_bytes(32))
      allow(Legion::Extensions::Mesh::Transport::Queues::GaiaOutbound).to receive(:new).and_return(queue)
      allow(Legion::Extensions::Mesh::Transport::GaiaRouterOwner).to receive(:new).with(channel: owner_channel, tenant_id: nil).and_return(owner)
      allow(Legion::Extensions::Mesh::Transport::Exchanges::Gaia).to receive(:new).with(channel: channel, tenant_id: nil).and_return(exchange)
      allow(actor).to receive(:create_dedicated_channel).and_return(channel)
      allow(actor).to receive(:create_dedicated_channel).with(ownership: true).and_return(owner_channel)
      allow(actor).to receive_messages(transport_connected?: true, transport_lite_mode?: false)
      expect(router.active?).to be(true)
      actor.send(:initialize)
    end

    def activate(**)
      actor.prepare
      actor.activate
      expect(actor.ready?).to be(true)
    end

    it 'reports subscription activation and the actual bridge outcome separately' do
      allow(actor.log).to receive(:info)
      allow(actor.log).to receive(:warn)
      activate
      allow(receiver).to receive(:route_outbound).and_return({ delivered: true }, { delivered: false, reason: :unmatched_reply })
      envelope = actor.send(:process_message, encrypted[:enciphered_message], metadata, info)
      expect(actor.runner_class.receive(**envelope)).to eq(success: true)
      expect { actor.runner_class.receive(**envelope) }.to raise_error(Legion::Extensions::Actors::UnrecoverableMessageError)
      expect(actor.log).to have_received(:info).with(a_string_including('action=gaia_subscribe role=router status=active elapsed_ms=')).once
      expect(actor.log).to have_received(:info).with(a_string_including('action=gaia_deliver role=router status=accepted elapsed_ms=')).once
      expect(actor.log).to have_received(:warn).with(a_string_including('action=gaia_deliver role=router status=rejected reason=invalid_reply')).once
    end

    it 'declares a temporary ownership queue and binds the receiving channel before activation' do
      expect(Legion::Extensions::Mesh::Transport::GaiaRouterOwner).to receive(:new).with(channel: owner_channel, tenant_id: nil).ordered.and_return(owner)
      expect(queue).to receive(:bind).with(exchange, routing_key: 'gaia.outbound').ordered
      expect(queue).to receive(:subscribe_with).once.ordered
      activate
      expect(channel).to receive(:basic_cancel).once.ordered
      expect(channel).to receive(:close).once.ordered
      expect(owner).to receive(:delete).once.ordered
      expect(owner_channel).to receive(:close).once.ordered
      expect(actor.cancel).to be(true)
      expect(actor.cancel).to be(true)
    end

    it 'abandons ownership cleanly if the receiving connection changes during prepare' do
      allow(owner_channel).to receive(:connection).and_return(double('different connection'))
      expect(owner_channel).to receive(:close)
      expect(channel).to receive(:close)
      expect(Legion::Extensions::Mesh::Transport::GaiaRouterOwner).not_to receive(:new)
      expect { actor.prepare }.to raise_error(IOError, 'GAIA router connection changed during prepare')
      expect(described_class.listener(role: :router)).to be_nil
    end

    it 'refuses a second router when the ownership queue cannot be declared' do
      allow(Legion::Extensions::Mesh::Transport::GaiaRouterOwner).to receive(:new).and_raise(IOError, 'already owned')
      expect(queue).not_to receive(:subscribe_with)
      expect { actor.prepare }.to raise_error(IOError, 'already owned')
      expect(described_class.listener(role: :router)).to be_nil
    end

    it 'releases ownership and the attachment claim when activation fails' do
      actor.prepare
      expect(owner).to receive(:delete)
      allow(queue).to receive(:subscribe_with).and_raise(IOError, 'consumer failure')
      expect { actor.activate }.to raise_error(IOError, 'consumer failure')
      expect(described_class.listener(role: :router)).to be_nil
    end

    it 'rejects malformed JSON, unsigned payloads and tampering even with cluster encryption' do
      activate
      expect(receiver).not_to receive(:route_outbound)
      invalid = [output, [], nil, 'secret', signed_frame.merge(bytes: Legion::JSON.dump(output.merge(content: 'untrusted'))),
                 signed_frame.merge(worker_id: 'worker-b'), signed_frame.merge(payload: output), signed_frame.merge(signature: '0' * 128)]
      (invalid.map { |entry| Legion::JSON.dump(entry) } + ['{"bad"']).each do |text|
        bad = Legion::Crypt.encrypt(text)
        headers[:iv] = bad[:iv]
        expect { actor.send(:process_message, bad[:enciphered_message], metadata, info) }
          .to raise_error(Legion::Extensions::Actors::UnrecoverableMessageError) do |error|
            expect(error.cause).to be_nil
            expect(error.message).not_to include('private', 'secret')
          end
      end
    end

    it 'propagates programming errors without original payload, receiver or cause' do
      activate
      envelope = actor.send(:process_message, encrypted[:enciphered_message], metadata, info)
      [ArgumentError, NoMethodError, IndexError, FrozenError, RuntimeError].each do |klass|
        allow(receiver).to receive(:route_outbound) { raise klass, 'private payload', cause: IOError.new('private cause') }
        expect { actor.runner_class.receive(**envelope) }.to raise_error(klass, 'GAIA frame processing failed') do |error|
          expect(error.cause).to be_nil
          expect(error.backtrace).to all(start_with('gaia_subscription.rb:'))
        end
      end
    end

    it 'never passes a provider-specific exception with a private payload to the host retry logger' do
      activate
      envelope = actor.send(:process_message, encrypted[:enciphered_message], metadata, info)
      provider_error = Class.new(StandardError).new('private detail')
      provider_error.instance_variable_set(:@data, 'private query')
      allow(receiver).to receive(:route_outbound) { raise provider_error, cause: RuntimeError.new('private cause') }
      expect { actor.runner_class.receive(**envelope) }.to raise_error(Legion::Extensions::Mesh::Helpers::GaiaRouter::DeliveryError) do |error|
        expect(error.cause).to be_nil
        expect(error.instance_variables).to be_empty
        expect(error.message).not_to include('private')
      end
    end

    it 'preserves a decoder programming error and excludes the frame and exception chain' do
      activate
      allow(Legion::Extensions::Mesh::Helpers::GaiaRouter::BrokerFrame).to receive(:open) do
        raise TypeError, 'private data', cause: RuntimeError.new('private cause')
      end
      expect { actor.send(:process_message, encrypted[:enciphered_message], metadata, info) }.to raise_error(TypeError) do |error|
        expect(error.cause).to be_nil
        expect(error.message).not_to include('private')
      end
    end

    it 'drops header authority and honors the actor selector when dispatching authenticated output' do
      activate
      expect(receiver).to receive(:route_outbound).with(payload: hash_including(worker_id: 'worker-a', id: 'response-1'), session: router)
                                                  .and_return(delivered: true)
      envelope = actor.send(:process_message, encrypted[:enciphered_message], metadata, info)
      expect(envelope[:payload].keys).to match_array(output.keys)
      expect(actor.find_function(function: 'stop')).to eq(:receive)
      expect(actor.runner_class.receive(**envelope)).to eq(success: true)
    end

    it 'refuses cleartext, a different exchange, and a forged route' do
      activate
      expect(receiver).not_to receive(:route_outbound)
      expect { actor.send(:process_message, 'plaintext', metadata, info) }.to raise_error(Legion::Extensions::Actors::UnrecoverableMessageError)
      info.exchange = 'agent'
      expect { actor.send(:process_message, encrypted[:enciphered_message], metadata, info) }
        .to raise_error(Legion::Extensions::Actors::UnrecoverableMessageError)
      info.exchange = 'gaia'
      info.routing_key = 'agent.worker-a'
      expect { actor.send(:process_message, encrypted[:enciphered_message], metadata, info) }
        .to raise_error(Legion::Extensions::Actors::UnrecoverableMessageError)
    end

    it 'lets the framework retry unavailable adapters and permanently rejects stale or replayed responses' do
      activate
      allow(receiver).to receive(:route_outbound).and_return({ delivered: false, reason: :no_adapter },
                                                             { delivered: false, reason: :unmatched_reply })
      envelope = actor.send(:process_message, encrypted[:enciphered_message], metadata, info)
      expect { actor.runner_class.receive(**envelope) }.to raise_error(IOError, 'GAIA output delivery failed')
      info.exchange = ''
      headers['x-retry-count'] = 1
      retried = actor.send(:process_message, encrypted[:enciphered_message], metadata, info)
      expect { actor.runner_class.receive(**retried) }.to raise_error(Legion::Extensions::Actors::UnrecoverableMessageError)
    end

    it 'does not retry an ambiguous channel send' do
      activate
      allow(receiver).to receive(:route_outbound).and_return(delivered: false, reason: :unconfirmed_delivery)
      envelope = actor.send(:process_message, encrypted[:enciphered_message], metadata, info)
      expect { actor.runner_class.receive(**envelope) }.to raise_error(Legion::Extensions::Actors::UnrecoverableMessageError)
    end
  end
end
