# frozen_string_literal: true

require 'bundler/setup'
require_relative 'fixtures/mesh_host'

Legion::Settings[:client] ||= {}
Legion::Settings[:client][:name] = 'test-agent'

require 'legion/extensions/mesh'

RSpec.configure do |config|
  config.example_status_persistence_file_path = '.rspec_status'
  config.disable_monkey_patching!
  config.expect_with(:rspec) { |c| c.syntax = :expect }
end
