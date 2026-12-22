# frozen_string_literal: true

require 'digest/sha2'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Mesh
      module Helpers
        module PreferenceProfile
          # Compose an already-scoped view. Open knowledge can corroborate an
          # existing setting, but it cannot create, alter or revoke one.
          module Turn
            MAX_ROWS = 64
            MAX_REFERENCES = 8
            REFERENCE = /\A(?:[0-9a-f]{64}|[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})\z/
            SETTING_FIELDS = %i[domain value source confidence scope task operation id fact_id evidence_ids evidence_digest
                                identity owner_id principal_id agent_id content role source_type].freeze

            include Legion::Logging::Helper
            extend self

            def resolve(seeds:, entries:, recall:, owner_id: nil, **)
              started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
              batches = [seeds, entries, recall]
              unless batches.all? { |batch| batch.is_a?(Array) && batch.size <= MAX_ROWS }
                log.warn 'action=turn_preferences status=rejected reason=invalid_batch'
                return { preferences: {}, recall: [] }
              end

              log.debug { "action=turn_preferences seeds=#{seeds.size} entries=#{entries.size} recall=#{recall.size}" }
              unless same_owner?(batches.flatten(1), owner_id)
                log.warn 'action=turn_preferences status=rejected reason=scope_mismatch'
                return { preferences: {}, recall: [] }
              end

              previous = seeds.filter_map { |row| typed(row, seed: true) }
              current = entries.filter_map { |row| typed(row, seed: false) }
              # Memory already returns one winner per domain. Resolve any mixed
              # inputs by source confidence, then apply the human's scoped edits.
              records = previous.sort_by { |row| row[:confidence] } + current
              selected = records.to_h { |row| [row[:domain], row] }
              winners = selected.transform_values(&:dup)
              remaining = join_evidence(recall, records, selected, winners)
              winners.delete_if { |_domain, row| row[:operation] == 'revoke' }
              winners.each_value { |row| row.delete(:evidence_digest) }
              elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
              log.info "action=turn_preferences selected=#{winners.size} remaining=#{remaining.size} elapsed_ms=#{elapsed_ms}"
              { preferences: winners, recall: remaining }
            end

            private

            def join_evidence(recall, records, selected, winners)
              recall.filter_map do |fact|
                next unless current_fact?(fact)

                match = linked_record(fact, records)
                next fact unless match

                corroborate(winners.fetch(match[:domain]), fact) if selected[match[:domain]].equal?(match) && fact[:value] == match[:value]
                nil
              end
            end

            def current_fact?(fact)
              return false unless fact.is_a?(Hash) && fact.keys.all?(Symbol)
              return false if fact.values_at(*Legion::Extensions::Mesh::Helpers::PreferenceProfile::INDIRECT, :role, :revoked, :superseded, :reason).any?

              %w[explicit inferred].include?(fact[:source]) && %w[standing project].include?(fact[:scope])
            end

            def same_owner?(rows, owner_id)
              records = rows.grep(Hash)
              people = records.flat_map { |row| row.values_at(:identity, :owner_id, :principal_id) }.compact
              people << owner_id unless owner_id.nil?
              agents = records.filter_map { |row| row[:agent_id] }
              [people, agents].all? do |ids|
                ids.all? { |id| id.is_a?(String) && !id.strip.empty? && !%w[anonymous default unknown].include?(id.strip.downcase) } &&
                  ids.uniq.size <= 1
              end
            end

            def setting?(row)
              return false unless row.is_a?(Hash) && (row.keys - SETTING_FIELDS).empty?
              return false unless %w[user human].include?(row.fetch(:role, 'user').to_s)
              return false unless row.fetch(:source_type, :human_direct).to_s == 'human_direct'
              return false if row.key?(:scope) && !%w[standing project turn].include?(row[:scope].to_s)

              !row.key?(:content) || row[:content] == row[:value]
            end

            def typed(row, seed:)
              return unless setting?(row)

              domain = row[:domain].to_s
              source = row.fetch(:source, seed ? nil : 'explicit').to_s
              return unless seed || source == 'explicit'
              return unless Legion::Extensions::Mesh::Helpers::PreferenceProfile::VALID_VALUES.key?(domain)

              return provenance(row).merge(domain: domain, source: source, operation: 'revoke') if !seed && row[:operation].to_s == 'revoke'
              return unless row.fetch(:operation, 'set').to_s == 'set'

              normalized = Legion::Extensions::Mesh::Helpers::PreferenceProfile.normalize_preference(
                domain: domain, value: row[:value], source: source
              )
              normalized&.merge(provenance(row))
            end

            def reference?(id)
              id.is_a?(String) && id.bytesize <= 64 && id.ascii_only? && REFERENCE.match?(id)
            end

            def provenance(row)
              refs = row[:evidence_ids].is_a?(Array) ? row[:evidence_ids].first(MAX_REFERENCES) : []
              result = { evidence_ids: [row[:id], *refs].select { |id| reference?(id) }.uniq.first(MAX_REFERENCES).map(&:dup) }
              %i[id fact_id evidence_digest].each { |key| result[key] = row[key].dup if reference?(row[key]) }
              result[:scope] = row[:scope].to_s.dup if %w[turn project standing].include?(row[:scope].to_s)
              result
            end

            def linked_record(fact, records)
              return unless fact[:kind] == 'preference' && reference?(fact[:id])
              return unless fact[:evidence_ids].is_a?(Array) && fact[:evidence_ids].size.between?(1, MAX_REFERENCES)
              return unless fact[:evidence_ids].all? { |id| reference?(id) }
              return unless Legion::Extensions::Mesh::Helpers::PreferenceProfile::VALID_VALUES[fact[:topic]]&.any? { |value| value.to_s == fact[:value] }

              records.reverse_each.find do |row|
                row[:domain] == fact[:topic] && same_source?(row, fact)
              end
            end

            # Never let one corroborating fact become the bridge to another.
            # Matching uses only original typed records, in either input order.
            def corroborate(winner, fact)
              winner[:evidence_ids] = (winner[:evidence_ids] | fact[:evidence_ids].map(&:dup)).first(MAX_REFERENCES)
              winner[:fact_id] = fact[:id].dup
            end

            def same_source?(record, fact)
              return false if record[:scope] && record[:scope] != fact[:scope]
              return true if record[:fact_id] == fact[:id] || record[:id] == fact[:id]
              return true if record[:evidence_ids].intersect?(fact[:evidence_ids])

              record[:evidence_digest] && fact[:evidence_ids].any? { |id| Digest::SHA256.hexdigest(id) == record[:evidence_digest] }
            end
          end
        end
      end
    end
  end
end
