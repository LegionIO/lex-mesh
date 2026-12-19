# frozen_string_literal: true

module Legion
  module Extensions
    module Mesh
      module Helpers
        module GaiaRouter
          module Internal
            def skip_routes(**)
              [:receive]
            end
          end
        end
      end
    end
  end
end
