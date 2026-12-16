# frozen_string_literal: true

# The integration example below runs in a clean Ruby process so it can load the
# real LegionIO actor/runner boundary without the lightweight actor doubles used
# by the unit specs in this extension.
require 'open3'
require 'rbconfig'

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

  it 'dispatches through the real Core runner and publishes gossip' do
    script = <<~'RUBY'
      require 'legion/logging'
      require 'legion/events'
      require 'legion/extensions/helpers/lex'
      require 'legion/runner'
      require 'legion/extensions/mesh'
      require 'legion/extensions/mesh/actors/gossip'

      Legion::Settings[:client] ||= {}
      Legion::Settings[:client][:name] = 'test-agent'
      $publish_count = 0

      Legion::Extensions::Mesh::Transport::Messages::Gossip.class_eval do
        define_method(:publish) { $publish_count += 1 }
      end

      legacy_actor_class = Class.new(Legion::Extensions::Actors::Every) do
        def runner_class
          Legion::Extensions::Mesh::Runners::Mesh
        end

        def runner_function
          :publish_gossip
        end

        def use_runner?
          true
        end

        def check_subtask?
          false
        end

        def generate_task?
          false
        end
      end

      legacy_actor_class.allocate.runner
      legacy_publish_count = $publish_count
      Legion::Extensions::Mesh::Actor::Gossip.allocate.runner

      puts "LEGACY_PUBLISH_COUNT=#{legacy_publish_count}"
      puts "GOSSIP_PUBLISH_COUNT=#{$publish_count - legacy_publish_count}"
    RUBY

    stdout, stderr, status = Open3.capture3(
      RbConfig.ruby,
      '-Ilib',
      '-rbundler/setup',
      stdin_data: script
    )

    expect(status).to be_success, stderr
    expect(stdout).to include('LEGACY_PUBLISH_COUNT=0')
    expect(stdout).to include('GOSSIP_PUBLISH_COUNT=1')
  end
end
