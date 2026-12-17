# frozen_string_literal: true

require 'spec_helper'

unless defined?(Legion::Extensions::Actors::Every)
  module Legion
    module Extensions
      module Actors
        class Every # rubocop:disable Lint/EmptyClass
        end
      end
    end
  end
end

$LOADED_FEATURES << 'legion/extensions/actors/every' unless $LOADED_FEATURES.include?('legion/extensions/actors/every')

require 'legion/extensions/mesh/actors/gossip'

RSpec.describe Legion::Extensions::Mesh::Actor::Gossip do
  it 'fires every 15 seconds' do
    expect(described_class.new.time).to eq(15)
  end

  it 'declares publish_gossip through the Core runner function accessor' do
    instance = described_class.allocate
    expect(instance.function).to eq(:publish_gossip)
  end
end
