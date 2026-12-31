# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/mesh/runners/task_request'

RSpec.describe Legion::Extensions::Mesh::Runners::TaskRequest do
  subject(:runner) { Legion::Extensions::Mesh::Client.new }

  describe '#request_task' do
    before do
      runner.register(agent_id: 'requester', capabilities: [:orchestration])
      runner.register(agent_id: 'worker-1', capabilities: [:code_review])
      runner.register(agent_id: 'worker-2', capabilities: %i[code_review testing])
    end

    it 'sends a task request to a specific agent by ID' do
      result = runner.request_task(from: 'requester', to: 'worker-1',
                                   task: 'review_code', payload: { file: 'app.rb' })
      expect(result[:success]).to be true
      expect(result[:correlation_id]).to be_a(String)
      expect(result[:delegation_id]).to start_with('del-')
      expect(result[:target_agent]).to eq('worker-1')
    end

    it 'routes to an agent by capability when to: is not a registered agent' do
      result = runner.request_task(from: 'requester', to: 'code_review',
                                   task: 'review_code', payload: {})
      expect(result[:success]).to be true
      expect(%w[worker-1 worker-2]).to include(result[:target_agent])
    end

    it 'returns error when no agent found for capability' do
      result = runner.request_task(from: 'requester', to: 'nonexistent_capability',
                                   task: 'do_thing', payload: {})
      expect(result[:success]).to be false
      expect(result[:reason]).to eq(:no_agent_found)
    end

    it 'applies changed task timeouts only to new requests and retains explicit zero' do
      start = Time.now
      allow(Time).to receive(:now).and_return(start)
      args = { from: 'requester', to: 'worker-1', task: 'review', payload: {} }
      first = runner.request_task(**args)
      Legion::Settings.with_overlay({ extensions: { mesh: { task_request: { timeout: 2 } } } }) do
        second = runner.request_task(**args)
        immediate = runner.request_task(**args, timeout: 0)
        expect(runner.expire_pending_tasks[:expired_ids]).to eq([immediate[:correlation_id]])
        allow(Time).to receive(:now).and_return(start + 2)
        expect(runner.expire_pending_tasks[:expired_ids]).to eq([second[:correlation_id]])
      end
      allow(Time).to receive(:now).and_return(start + 29)
      expect(runner.expire_pending_tasks[:expired_ids]).to be_empty
      allow(Time).to receive(:now).and_return(start + 30)
      expect(runner.expire_pending_tasks[:expired_ids]).to eq([first[:correlation_id]])
    end

    it 'does not admit a task or retain live work when routing is disabled' do
      Legion::Settings.with_overlay({ extensions: { mesh: { routing: { max_hops: 0 } } } }) do
        result = runner.request_task(from: 'requester', to: 'worker-1', task: 'review', payload: {})
        expect(result).to eq(success: false, reason: :max_hops_exceeded)
        expect(runner.pending_task_stats[:pending_count]).to eq(0)
        expect(runner.delegation_stats).to include(total: 0, active: 0)
        expect(runner.mesh_status[:message_count]).to eq(0)
      end
    end

    it 'does not coerce an invalid hop limit or leave a delegation behind' do
      Legion::Settings.with_overlay({ extensions: { mesh: { routing: { max_hops: false } } } }) do
        expect { runner.request_task(from: 'requester', to: 'worker-1', task: 'review', payload: {}) }.to raise_error(ArgumentError, /max_hops/)
      end
      expect(runner.delegation_stats[:total]).to eq(0)
    end

    it 'cancels pending work and revokes the delegation when routing changes during dispatch' do
      allow(runner).to receive(:send_message).and_wrap_original do |send_message, **message|
        Legion::Settings.with_overlay({ extensions: { mesh: { routing: { max_hops: 0 } } } }) { send_message.call(**message) }
      end
      result = runner.request_task(from: 'requester', to: 'worker-1', task: 'review', payload: {})
      expect(result).to eq(success: false, reason: :max_hops_exceeded)
      expect(runner.pending_task_stats[:pending_count]).to eq(0)
      expect(runner.delegation_stats).to include(total: 1, active: 0)
    end

    it 'rejects invalid timeouts before creating a delegation' do
      Legion::Settings.with_overlay({ extensions: { mesh: { task_request: { timeout: false } } } }) do
        expect { runner.request_task(from: 'requester', to: 'worker-1', task: 'review', payload: {}) }.to raise_error(ArgumentError, /task_timeout/)
      end
      expect(runner.delegation_stats[:total]).to eq(0)
    end

    it 'does not replace an inactive exact target with a same-named capability' do
      registry = runner.send(:mesh_registry)
      registry.agents['worker-1'][:status] = :offline
      runner.register(agent_id: 'substitute', capabilities: ['worker-1'])
      result = runner.request_task(from: 'requester', to: 'worker-1', task: 'review', payload: {})
      expect(result).to include(success: false, reason: :no_agent_found)
      expect(runner.pending_task_stats[:pending_count]).to eq(0)
      expect(runner.delegation_stats[:total]).to eq(0)
      expect(runner.mesh_status[:message_count]).to eq(0)
    end

    it 'retires both pending work and the delegation if the target vanishes during routing' do
      allow(runner).to receive(:send_message).and_wrap_original do |send_message, **message|
        runner.send(:mesh_registry).unregister_agent('worker-1')
        send_message.call(**message)
      end
      result = runner.request_task(from: 'requester', to: 'worker-1', task: 'review', payload: {})
      expect(result).to eq(success: false, reason: :no_live_recipient)
      expect(runner.pending_task_stats[:pending_count]).to eq(0)
      expect(runner.delegation_stats).to include(total: 1, active: 0)
      expect(runner.mesh_status[:message_count]).to eq(0)
    end

    it 'rejects a capability-selected worker that withdraws the requested capability before routing' do
      allow(runner).to receive(:send_message).and_wrap_original do |send_message, **message|
        runner.register(agent_id: message.fetch(:to), capabilities: [:code_review])
        send_message.call(**message)
      end

      result = runner.request_task(from: 'requester', to: 'testing', task: 'test', payload: {})
      expect(result).to eq(success: false, reason: :no_live_recipient)
      expect(runner.find_agents(capability: :testing)[:agents]).to be_empty
      expect(runner.pending_task_stats[:pending_count]).to eq(0)
      expect(runner.delegation_stats).to include(total: 1, active: 0)
      expect(runner.mesh_status[:message_count]).to eq(0)
    end

    it 'keeps an explicitly addressed agent eligible when its advertised capabilities change' do
      allow(runner).to receive(:send_message).and_wrap_original do |send_message, **message|
        runner.register(agent_id: message.fetch(:to), capabilities: [])
        send_message.call(**message)
      end

      result = runner.request_task(from: 'requester', to: 'worker-2', task: 'test', payload: {})
      expect(result).to include(success: true, target_agent: 'worker-2')
      expect(runner.pending_task_stats[:pending_count]).to eq(1)
    end

    it 'registers a pending request' do
      result = runner.request_task(from: 'requester', to: 'worker-1',
                                   task: 'review', payload: {}, timeout: 60)
      expect(runner.send(:task_pending).pending?(correlation_id: result[:correlation_id])).to be true
    end
  end

  describe '#handle_task_reply' do
    it 'resolves a pending request' do
      runner.register(agent_id: 'req', capabilities: [])
      runner.register(agent_id: 'wrk', capabilities: [:work])

      req = runner.request_task(from: 'req', to: 'wrk', task: 'test', payload: {})
      result = runner.handle_task_reply(
        correlation_id: req[:correlation_id],
        result:         { status: :completed, output: 'done' }
      )
      expect(result[:success]).to be true
      expect(result[:resolved]).to be true
    end

    it 'returns not_found for unknown correlation_id' do
      result = runner.handle_task_reply(correlation_id: 'unknown', result: {})
      expect(result[:success]).to be false
      expect(result[:reason]).to eq(:not_found)
    end
  end

  describe '#pending_task_stats' do
    it 'returns count of pending requests' do
      runner.register(agent_id: 'a', capabilities: [])
      runner.register(agent_id: 'b', capabilities: [:work])
      runner.request_task(from: 'a', to: 'b', task: 't', payload: {})
      stats = runner.pending_task_stats
      expect(stats[:success]).to be true
      expect(stats[:pending_count]).to be >= 1
    end
  end

  describe '#expire_pending_tasks' do
    it 'expires timed-out requests' do
      result = runner.expire_pending_tasks
      expect(result[:success]).to be true
      expect(result[:expired_count]).to eq(0)
    end
  end
end
