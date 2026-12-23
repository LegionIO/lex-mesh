# frozen_string_literal: true

class MeshFixtureReceiver
  attr_reader :inputs, :outputs, :receipts

  def initialize(**)
    @inputs = []
    @outputs = []
    @receipts = []
  end

  def ingest_from_payload(payload:, session:, **)
    @inputs << [payload, session]
    { ingested: true }
  end

  def route_outbound(payload:, session:, **)
    @outputs << [payload, session]
    { delivered: true }
  end

  def confirm_delivery(payload:, session:, **)
    @receipts << [payload, session]
    { success: true, confirmed: true }
  end
end

# Run the same role, delivery, replay and shutdown checks with either loader.
module MeshDeliveryCases
  class << self
    def run(**, &)
      raise 'only the in-process transport is permitted here' unless Legion::Transport::Connection.lite_mode?

      Legion::Transport::Connection.setup
      Legion::Settings.loader.settings[:data] = { connected: false }
      Legion::Settings.loader.settings[:api] = { lex_routes: { enabled: true } }
      Legion::Settings[:client][:name] = 'test-agent'
      Legion::Settings[:extensions][:mesh].merge!(workers: 3, client_name: 'test-agent')

      receiver = MeshFixtureReceiver.new
      raise 'unexpected default subscription' unless yield.empty?

      agent = Legion::Extensions::Mesh::Helpers::GaiaRouter.attach(role: :agent, receiver: receiver, worker_id: 'worker-a')
      worker_only = yield
      raise 'wrong worker role' unless worker_only.map(&:class) == [Legion::Extensions::Mesh::Actor::GaiaInbound]

      cancel_frame_subscriptions(actors: worker_only)
      check_recovery
      router = Legion::Extensions::Mesh::Helpers::GaiaRouter.attach(role: :router, receiver: receiver, allowed_worker_ids: ['worker-a'])
      actors = yield
      check_actors(actors: actors)
      check_delivery(agent: agent, router: router, receiver: receiver)
      cancel_frame_subscriptions(actors: actors)
      router_only = yield
      raise 'wrong router role' unless router_only.map(&:class) == [Legion::Extensions::Mesh::Actor::GaiaOutbound]

      cancel_frame_subscriptions(actors: router_only)
      router.close!
      check_receipts(receiver: receiver, &)
      Legion::Settings[:extensions][:mesh][:runners] = { gaia_inbound: { enabled: false } }
      agent = Legion::Extensions::Mesh::Helpers::GaiaRouter.attach(role: :agent, receiver: receiver, worker_id: 'worker-a')
      raise 'disabled actor started' unless yield.empty?

      agent.close!
    ensure
      Legion::Transport::Connection.shutdown if Legion::Transport::Connection.lite_mode?
    end

    private

    def check_recovery
      replacement = Legion::Extensions::Mesh::Actor::GaiaInbound.new
      replacement.prepare
      retired = replacement.subscription_channel
      retired.close
      replacement.activate
      raise 'closed channel was reused' if replacement.subscription_channel.equal?(retired)
      raise 'replacement was not activated' unless replacement.ready?

      cancel_frame_subscriptions(actors: [replacement])
    end

    def check_actors(actors:)
      raise 'duplicate or missing consumer' unless actors.size == 2

      actors.each do |actor|
        raise 'task pipeline enabled' if actor.use_runner? || actor.check_subtask? || actor.generate_task?
        raise 'selector influenced by message' unless actor.find_function(function: 'stop') == :receive

        actor.prepare
        actor.activate
      end
    end

    def check_pending_limit(router:, input:)
      listener = Legion::Extensions::Mesh::Helpers::GaiaRouter.listener(role: :agent)
      frames = %w[first second third].map do |id|
        Legion::Extensions::Mesh::Transport::Messages::GaiaInboundReceive.new(frame: input.merge(id: id))
      end
      Legion::Settings.with_overlay({ extensions: { mesh: { gaia_router: { max_pending: 129 } } } }) do
        listener.authorize_local(message: frames[0], sender: router)
        raise 'out of range pending limit accepted'
      rescue ArgumentError => e
        raise unless e.message.include?('max_pending')
      end
      first = listener.authorize_local(message: frames[0], sender: router)
      second = listener.authorize_local(message: frames[1], sender: router)
      raise 'missing proof' unless first && second

      Legion::Settings.with_overlay({ extensions: { mesh: { gaia_router: { max_pending: 1 } } } }) do
        raise 'pending limit ignored' if listener.authorize_local(message: frames[2], sender: router)

        listener.revoke_local(proof: second)
        raise 'outstanding proof was evicted' if listener.authorize_local(message: frames[2], sender: router)

        listener.revoke_local(proof: first)
        third = listener.authorize_local(message: frames[2], sender: router)
        raise 'slot not released' unless third

        listener.revoke_local(proof: third)
      end
    end

    def check_delivery(agent:, router:, receiver:)
      input = { id: 'message-1', worker_id: 'worker-a', route_token: '0' * 64, channel_id: :cli, principal_id: 'user-1',
                received_at: '2026-12-18T17:00:00Z', routed_at: '2026-12-18T17:00:04Z', content: 'sample' }
      output = { id: 'output-1', worker_id: 'worker-a', route_token: '0' * 64, channel_id: :cli, in_reply_to: 'message-1',
                 metadata: { identity: 'user-1' }, content: 'reply' }

      check_pending_limit(router: router, input: input)

      # A structurally valid raw publication, even on the correct route, carries no
      # local delivery capability. A replay after the real handoff is also refused.
      Legion::Extensions::Mesh::Transport::Messages::GaiaInboundReceive.new(frame: input).publish
      raise 'untrusted local input' unless receiver.inputs.empty?
      raise 'publish rejected' unless router.publish_input(frame: input, worker_id: 'worker-a')[:success]
      raise 'reply rejected' unless agent.publish_output(frame: output)[:success]

      Legion::Extensions::Mesh::Transport::Messages::GaiaOutboundReceive.new(frame: output).publish
      raise 'wrong input' unless receiver.inputs == [[Legion::JSON.load(Legion::JSON.dump(input)), agent]]
      raise 'wrong output' unless receiver.outputs == [[Legion::JSON.load(Legion::JSON.dump(output)), router]]

      agent.close!
      raise 'stale attachment' if router.publish_input(frame: input, worker_id: 'worker-a')[:success]
    end

    def check_receipts(receiver:)
      receipt = { kind: 'teams_delivery_v1', id: 'output-2', worker_id: 'worker-a', in_reply_to: 'message-2',
                  binding: 'a' * 64, response_id: 'teams-message', expires_at: Time.now.to_i + 60 }
      [[true, false], [false, true], [true, true]].each do |send, receive|
        router = Legion::Extensions::Mesh::Helpers::GaiaRouter.attach(
          role: :router, receiver: receiver, allowed_worker_ids: ['worker-a'], delivery_receipts: send
        )
        agent = Legion::Extensions::Mesh::Helpers::GaiaRouter.attach(
          role: :agent, receiver: receiver, worker_id: 'worker-a', delivery_receipts: receive
        )
        actors = yield
        check_actors(actors: actors)
        accepted = router.publish_receipt(receipt: receipt, worker_id: 'worker-a')[:success]
        raise 'receipt opt-in ignored' unless accepted == (send && receive)

        Legion::Extensions::Mesh::Transport::Messages::GaiaInboundReceive.new(frame: receipt).publish
        raise 'receipt became a conversation' unless receiver.inputs.one? && receiver.outputs.one?
        raise 'receipt missing, misdirected or replayed' unless receiver.receipts == (accepted ? [[receipt, agent]] : [])

        cancel_frame_subscriptions(actors: actors)
        agent.close!
        router.close!
      end
    end

    def cancel_frame_subscriptions(actors:, **)
      actors.each do |actor|
        consumer = actor.instance_variable_get(:@consumer)
        channel = actor.instance_variable_get(:@queue).channel
        actor.cancel
        actor.cancel
        if Legion::Extensions::Actors::Subscription.method_defined?(:wait_for_callbacks) && !actor.wait_for_callbacks(deadline: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC))
          raise 'GAIA callbacks did not drain'
        end
        raise 'consumer leaked' unless consumer.cancelled?
        raise 'channel leaked' if channel.open?
      end
    end
  end
end
