# frozen_string_literal: true

require 'legion/settings'
require 'legion/settings/helper'
require 'legion/settings/deep_merge'
require 'legion/extensions/mesh/settings'

module Legion
  module Extensions
    module Mesh
      module Helpers
        module Policy
          extend Legion::Settings::Helper

          class << self
            def preferences(**)
              policy = section(:preferences)
              Legion::Extensions::Mesh::PREFERENCE_LIMITS.each do |key, ceiling|
                capacity!(policy[key], key, ceiling)
              end
              %i[cache_ttl lookup_ttl query_ttl].each { |key| duration!(policy[key], key) }
              fraction!(policy[:trust_threshold], :trust_threshold)
              policy[:source_confidence] = weights(policy[:source_confidence])
              raise ArgumentError, 'preferences.defaults must be a hash' unless policy[:defaults].is_a?(Hash)

              policy.freeze
            end

            def interval(actor:, **)
              duration!(section(:intervals).fetch(actor), actor)
            end

            def max_pending(**)
              capacity!(section(:gaia_router)[:max_pending], :max_pending, Legion::Extensions::Mesh::MAX_LOCAL_PROOFS)
            end

            private

            # A standalone client may load just one helper before host autobuild.
            # Merge a fresh copy so partial settings never change the defaults.
            def section(name)
              config = settings
              raise ArgumentError, 'extensions.mesh must be a hash' unless config.is_a?(Hash)

              defaults = Legion::Extensions::Mesh.default_settings.fetch(name)
              return defaults unless config.key?(name)
              raise ArgumentError, "extensions.mesh.#{name} must be a hash" unless config[name].is_a?(Hash)

              Legion::Settings::DeepMerge.merge_defaults(defaults: defaults, settings: config[name])
            end

            def capacity!(value, key, ceiling)
              return value if value.is_a?(Integer) && value.between?(1, ceiling)

              raise ArgumentError, "extensions.mesh #{key} must be an integer between 1 and #{ceiling}"
            end

            def duration!(value, key)
              return value if value.is_a?(Integer) && value.positive?

              raise ArgumentError, "extensions.mesh #{key} must be a positive integer in seconds"
            end

            def fraction!(value, key)
              return if value.is_a?(Numeric) && value.real? && value.finite? && value.positive? && value <= 1

              raise ArgumentError, "extensions.mesh #{key} must be greater than zero and at most one"
            end

            def weights(values)
              sources = Legion::Extensions::Mesh.default_settings[:preferences][:source_confidence].keys
              raise ArgumentError, 'preferences.source_confidence contains an invalid source' unless values.is_a?(Hash) && (values.keys - sources).empty?

              values.each { |source, value| fraction!(value, source) }
              unless values.except(:explicit).values.all? { |weight| weight < values[:explicit] }
                raise ArgumentError, 'explicit preferences must outrank all inferred sources'
              end

              # The defaults marker identifies a public baseline, never an observation.
              values.transform_keys(&:to_s).merge('defaults' => 0.0).freeze
            end
          end
        end
      end
    end
  end
end
