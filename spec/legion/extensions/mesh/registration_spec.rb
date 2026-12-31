# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/mesh/runners/gaia_inbound'
require 'legion/extensions/mesh/runners/gaia_outbound'

RSpec.describe 'Mesh runner registration' do
  it 'declares the callable operations with matching required keywords and explicit outcomes' do
    runners = [Legion::Extensions::Mesh::Runners::Mesh, Legion::Extensions::Mesh::Runners::Preferences,
               Legion::Extensions::Mesh::Runners::Delegation, Legion::Extensions::Mesh::Runners::TaskRequest,
               Legion::Extensions::Mesh::Runners::GaiaInbound, Legion::Extensions::Mesh::Runners::GaiaOutbound]

    runners.each do |runner|
      runner.public_instance_methods(false).each do |operation|
        definition = runner.definition_for(operation)
        parameters = runner.instance_method(operation).parameters
        required = parameters.filter_map { |kind, name| name if kind == :keyreq }

        expect(definition[:inputs].select { |_, field| field[:required] }.keys).to match_array(required)
        expect(definition[:outputs]).to include(success: { type: :boolean })
        expect(parameters.map(&:first)).to include(:keyrest)
      end
    end
  end
end
