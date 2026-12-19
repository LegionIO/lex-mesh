# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/mesh/actors/gossip'

RSpec.describe Legion::Extensions::Mesh::Actor::Gossip do
  it 'fires every 15 seconds' do
    expect(described_class.allocate.time).to eq(15)
  end

  it 'declares publish_gossip through the Core runner function accessor' do
    instance = described_class.allocate
    expect(instance.function).to eq(:publish_gossip)
  end
end
