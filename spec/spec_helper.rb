# frozen_string_literal: true

require 'bundler/setup'
require_relative 'fixtures/mesh_host'

require 'legion/extensions/mesh'
require 'legion/extensions/mesh/client'

Legion::Settings[:client][:name] = 'different-host'
Legion::Settings[:extensions][:mesh][:client_name] = 'test-agent'

RSpec.configure do |config|
  config.example_status_persistence_file_path = '.rspec_status'
  config.disable_monkey_patching!
  config.expect_with(:rspec) { |c| c.syntax = :expect }
end
