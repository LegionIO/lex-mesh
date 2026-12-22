# frozen_string_literal: true

require 'legion/extensions/mesh/settings'
require 'legion/extensions/mesh/runners/mesh'
require 'legion/extensions/mesh/runners/preferences'
require 'legion/extensions/mesh/runners/delegation'
require 'legion/extensions/mesh/runners/task_request'
require 'legion/extensions/mesh/helpers/preference_profile'
require 'legion/extensions/mesh/helpers/pending_requests'
require 'legion/extensions/mesh/helpers/topology'
require 'legion/extensions/mesh/helpers/registry'

module Legion
  module Extensions
    module Mesh
      class Client
        include Legion::Extensions::Mesh::Runners::Mesh
        include Legion::Extensions::Mesh::Runners::Preferences
        include Legion::Extensions::Mesh::Runners::Delegation
        include Legion::Extensions::Mesh::Runners::TaskRequest

        def initialize(**opts)
          @opts = opts
          @mesh_registry = Legion::Extensions::Mesh::Helpers::Registry.new # rubocop:disable Legion/Singleton/UseInstance
          @pending_requests = Legion::Extensions::Mesh::Helpers::PendingRequests.new
        end

        def segments(**)
          [:mesh]
        end

        private

        attr_reader :mesh_registry

        def pending_requests(**)
          @pending_requests
        end
      end
    end
  end
end
