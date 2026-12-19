# frozen_string_literal: true

require 'legion/transport'

module Legion
  module Extensions
    module Mesh
      module Transport
        module Exchanges
          class Gaia < Legion::Transport::Exchange
            def exchange_name(**)
              'gaia'
            end
          end
        end
      end
    end
  end
end
