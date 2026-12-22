# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/mesh/actors/gossip_listener'

RSpec.describe Legion::Extensions::Mesh::Actor::GossipListener do
  subject(:actor) { described_class.allocate }

  describe '#runner_class' do
    it 'returns the Mesh runner module' do
      expect(actor.runner_class).to eq(Legion::Extensions::Mesh::Runners::Mesh)
    end
  end

  describe '#runner_function' do
    it 'returns dispatch_gossip_message' do
      expect(actor.runner_function).to eq('dispatch_gossip_message')
    end
  end

  describe '#use_runner?' do
    it 'returns false (actor handles dispatch directly without runner pipeline)' do
      expect(actor.use_runner?).to be false
    end
  end

  describe '#check_subtask?' do
    it 'returns false' do
      expect(actor.check_subtask?).to be false
    end
  end

  describe '#generate_task?' do
    it 'returns false' do
      expect(actor.generate_task?).to be false
    end
  end

  describe '#queue' do
    it 'returns the Gossip queue class' do
      expect(actor.queue).to eq(Legion::Extensions::Mesh::Transport::Queues::Gossip)
    end
  end

  describe '#enabled?' do
    it 'is enabled with the active transport' do
      Legion::Settings.with_overlay({ transport: { connected: true } }) { expect(actor.enabled?).to be(true) }
    end

    it 'is disabled while the transport is disconnected' do
      Legion::Settings.with_overlay({ transport: { connected: false } }) { expect(actor.enabled?).to be(false) }
    end
  end
end
