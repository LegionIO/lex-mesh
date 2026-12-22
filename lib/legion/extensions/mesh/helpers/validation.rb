# frozen_string_literal: true

require 'legion/extensions/mesh/settings'

module Legion
  module Extensions
    module Mesh
      module Helpers
        module Validation
          class << self
            def validate_goal_providers!(providers:, **)
              keys = %i[requester capability node agent_id]
              return if providers.is_a?(Array) && providers.all? do |rule|
                rule.is_a?(Hash) && rule.size == keys.size && keys.all? do |key|
                  rule[key].is_a?(String) && !rule[key].strip.empty? && rule[key] == rule[key].strip
                end
              end

              raise ArgumentError, 'extensions.mesh.goal_providers requires requester, capability, node and agent_id strings'
            end

            def validate_preferences!(preferences:, **)
              raise ArgumentError, 'extensions.mesh.preferences must be a hash' unless preferences.is_a?(Hash)
              raise ArgumentError, 'preferences.defaults must be a hash' unless preferences[:defaults].is_a?(Hash)

              Legion::Extensions::Mesh::PREFERENCE_LIMITS.each do |key, ceiling|
                validate_capacity!(value: preferences[key], key: key, ceiling: ceiling)
              end
              %i[cache_ttl lookup_ttl query_ttl].each { |key| validate_duration!(value: preferences[key], key: key) }
              validate_fraction!(preferences[:trust_threshold], :trust_threshold)
              validate_weights!(preferences[:source_confidence])
            end

            def validate_duration!(value:, key:, **)
              return if value.is_a?(Integer) && value.positive?

              raise ArgumentError, "extensions.mesh #{key} must be a positive integer in seconds"
            end

            def validate_count!(value:, key:, **)
              return if value.is_a?(Integer) && !value.negative?

              raise ArgumentError, "extensions.mesh #{key} must be a nonnegative integer"
            end

            def validate_ttl!(value:, key:, **)
              return if value.is_a?(Numeric) && value.real? && value.finite? && !value.negative?

              raise ArgumentError, "#{key} must be a finite nonnegative number of seconds"
            end

            def validate_capacity!(value:, key:, ceiling:, **)
              return if value.is_a?(Integer) && value.between?(1, ceiling)

              raise ArgumentError, "extensions.mesh #{key} must be an integer between 1 and #{ceiling}"
            end

            private

            def validate_fraction!(value, key)
              return if value.is_a?(Numeric) && value.real? && value.finite? && value.positive? && value <= 1

              raise ArgumentError, "extensions.mesh #{key} must be greater than zero and at most one"
            end

            def validate_weights!(values)
              sources = Legion::Extensions::Mesh::PREFERENCE_SOURCES
              unless values.is_a?(Hash) && values.size == sources.size && sources.all? { |source| values.key?(source) }
                raise ArgumentError, 'preferences.source_confidence contains an invalid source'
              end

              values.each { |source, value| validate_fraction!(value, source) }
              return if values.all? { |source, value| source == :explicit || value < values[:explicit] }

              raise ArgumentError, 'explicit preferences must outrank all inferred sources'
            end
          end
        end
      end
    end
  end
end
