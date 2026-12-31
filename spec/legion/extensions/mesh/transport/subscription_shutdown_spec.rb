# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/mesh/transport/gaia_subscription'
require 'legion/extensions/mesh/transport/peer_subscription'

RSpec.describe 'Mesh shutdown on a callback-aware host' do
  # The shared fixture exercises the earlier host contract. Model the newer
  # contract separately so the suite verifies both without requiring LegionIO.
  let(:host) do
    Class.new(Legion::Extensions::Actors::Subscription) do
      def cancel(**)
        @closed = true
      end

      def wait_for_callbacks(**)
        @closed && !@in_flight
      end

      def transport_lite_mode?(**) = true
    end
  end

  before { stub_const('Legion::Extensions::Actors::Subscription', host) }

  it 'closes callback admission on every unclaimed worker even without a session or queue' do
    actors = %i[agent router].flat_map do |role|
      receiver = Class.new(host) do
        include Legion::Extensions::Mesh::Transport::GaiaSubscription

        define_method(:role) { role }
      end
      Array.new(3) { receiver.allocate }
    end

    actors.each do |actor|
      expect(actor.cancel).to be(true)
      expect(actor.wait_for_callbacks).to be(true)
      expect(actor.cancel).to be(true)
    end
  end

  [Legion::Extensions::Mesh::Transport::PeerSubscription, Legion::Extensions::Mesh::Transport::GaiaSubscription].each do |subscription|
    it "lets #{subscription} finish an in-flight delivery before draining" do
      receiver = Class.new(host) do
        include subscription

        def role(**) = :agent
      end
      actor = receiver.allocate
      actor.instance_variable_set(:@session, Object.new)
      actor.instance_variable_set(:@queue, Object.new)
      actor.instance_variable_set(:@activated, true)
      actor.instance_variable_set(:@in_flight, true)

      expect(actor.cancel).to be(true)
      expect(actor.wait_for_callbacks).to be(false)
      actor.instance_variable_set(:@in_flight, false)
      expect(actor.wait_for_callbacks).to be(true)
      expect(actor.cancel).to be(true)
    end
  end
end
