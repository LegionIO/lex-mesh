# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/mesh/actors/silence_watchdog'

RSpec.describe 'Mesh operation logs' do
  let(:client) { Legion::Extensions::Mesh::Client.new }
  let(:profile) { Legion::Extensions::Mesh::Helpers::PreferenceProfile }
  let(:events) { [] }
  let(:logger) { Legion::Logging::TaggedLogger.new(segments: [:mesh], level: :debug) }

  before do
    allow(Legion::Logging).to receive(:emit_tagged) { |level, text, **| events << [level, text] }
    allow(client).to receive(:log).and_return(logger)
  end

  it 'distinguishes local routing from a rejected attempt and keeps runner results' do
    client.register(agent_id: 'target')
    expect(client.send_message(from: 'local', to: 'target')).to include(sent: true, count: 1)
    expect(client.send_message(from: 'local', to: 'missing')).to include(sent: false, error: :no_live_recipient)
    expect(events).to include(
      [:debug, a_string_including('action=send_message from=local to=target')],
      [:info, a_string_matching(/action=send_message status=routed pattern=unicast recipients=1 elapsed_ms=\d/)],
      [:warn, a_string_including('action=send_message status=rejected reason=no_live_recipient')]
    )
  end

  it 'reports delegation transitions, missing targets and successful task replies' do
    client.register(agent_id: 'worker')
    delegated = client.delegate(from: 'caller', to: 'worker', task_context: 'demo')
    expect(client.complete_delegation(delegation_id: delegated[:delegation_id])).to include(success: true)
    expect(client.request_task(from: 'caller', to: 'missing', task: 'demo', payload: {})).to include(success: false)
    task = client.request_task(from: 'caller', to: 'worker', task: 'demo', payload: {})
    expect(client.handle_task_reply(correlation_id: task.fetch(:correlation_id), result: {})).to include(resolved: true)
    expect(events).to include(
      [:info, a_string_matching(/action=delegate status=created .*elapsed_ms=\d/)],
      [:info, a_string_matching(/action=complete_delegation .*status=completed elapsed_ms=\d/)],
      [:warn, a_string_including('action=request_task status=rejected reason=no_agent_found')],
      [:info, a_string_matching(/action=handle_task_reply resolved=true elapsed_ms=\d/)]
    )
  end

  it 'distinguishes routine actor cadence, a disconnected publisher and a rejected gossip submission' do
    actor = Legion::Extensions::Mesh::Actor::SilenceWatchdog.allocate
    allow(actor).to receive(:log).and_return(logger)
    expect(actor.time).to be_positive
    allow(client).to receive(:transport_connected?).and_return(false, true, true)
    publisher = double('gossip message')
    allow(Legion::Extensions::Mesh::Transport::Messages::Gossip).to receive(:new).and_return(publisher)
    allow(publisher).to receive(:publish).and_return({ status: :failed, accepted: false }, nil)
    expect(client.publish_gossip).to include(success: false, reason: :no_transport)
    expect(client.publish_gossip).to include(success: false, reason: :publish_failed)
    expect(client.publish_gossip).to include(success: true)
    expect(events).to include(
      [:debug, a_string_including('action=schedule_silence_watchdog interval_seconds=')],
      [:debug, a_string_matching(/action=publish_gossip round=1 .*reason=no_transport/)],
      [:warn, a_string_matching(/action=publish_gossip round=2 .*status=failed accepted=false/)],
      [:info, a_string_matching(/action=publish_gossip round=3 .*status=submitted/)]
    )
  end

  it 'reports a pending peer lookup, a resolved callback and an invalid profile' do
    allow(client).to receive(:transport_connected?).and_return(true)
    allow(client).to receive(:publish_preference_query).and_return(accepted: true, status: :accepted)
    pending = client.query_preferences(target_agent_id: 'worker', callback: ->(_) {})
    response = { responding_agent_id: 'worker', correlation_id: pending.fetch(:correlation_id) }
    expect(client.handle_preference_response(**response, profile: { unexpected: true })).to eq(success: false, resolved: false)
    expect(client.handle_preference_response(**response, profile: {})).to eq(success: true, resolved: true)
    expect(events).to include(
      [:info, a_string_matching(/action=query_preferences source=pending .*elapsed_ms=\d/)],
      [:warn, a_string_including('action=handle_preference_response status=rejected reason=invalid_profile')],
      [:info, a_string_matching(/action=handle_preference_response resolved=true elapsed_ms=\d/)]
    )
  ensure
    profile.clear_mesh_cache!(agent_id: 'worker')
  end

  it 'reports GAIA projection counts and scope decisions without changing the selected preferences' do
    allow(Legion::Extensions::Mesh::Helpers::PreferenceProfile::Turn).to receive(:log).and_return(logger)
    allow(profile).to receive(:log).and_return(logger)
    entry = { domain: 'tone', value: 'formal', source: 'explicit' }
    expect(profile.for_turn(entries: [entry])[:preferences].size).to eq(1)
    expect(profile.for_turn(entries: [entry.merge(identity: 'person')], owner_id: 'other')[:preferences]).to be_empty
    expect(profile.update_from_observation(owner_id: 'person', agent_id: 'worker', signals: { role: 'assistant' })).to include(updated: false)
    expect(events).to include(
      [:debug, a_string_including('action=turn_preferences seeds=0 entries=1 recall=0')],
      [:info, a_string_matching(/action=turn_preferences selected=1 remaining=0 elapsed_ms=\d/)],
      [:warn, a_string_including('action=turn_preferences status=rejected reason=scope_mismatch')],
      [:debug, a_string_including('action=update_from_observation status=skipped reason=identity_mismatch')]
    )
  end
end
