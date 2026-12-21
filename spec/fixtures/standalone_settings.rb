# frozen_string_literal: true

require 'tempfile'
require 'legion/settings'

# Load user configuration before loading any Mesh code. This process has no
# extension loader, actor doubles, or daemon.
Tempfile.create(['mesh', '.json']) do |file|
  initial = { client_name: 'first', preferences: { defaults: { tone: 'formal' } }, capabilities: ['search'] }
  File.write(file.path, Legion::JSON.dump({ extensions: { mesh: initial, other: { active: false } } }))
  Legion::Settings.load(config_file: file.path)

  require 'legion/extensions/mesh/helpers/preference_profile'

  profile = Legion::Extensions::Mesh::Helpers::PreferenceProfile
  raise 'standalone defaults missing' unless profile.default_profile.slice(:tone, :format) == { tone: :formal, format: :structured }

  normalized = profile.normalize_preference(domain: :tone, value: :casual)
  raise 'standalone weights missing' unless (normalized[:confidence] - 1.0).abs < Float::EPSILON

  require 'legion/extensions/mesh/client'

  client = Legion::Extensions::Mesh::Client.new
  raise 'initial heartbeat failed' unless client.heartbeat(agent_id: 'first')[:alive]
  raise 'initial capabilities missing' unless client.find_agents(capability: :search)[:agents] == ['first']

  later = { client_name: 'second', capabilities: [], preferences: { source_confidence: { observation: 0.35 } },
            routing: { message_history_limit: 0 }, task_request: { timeout: 0 } }
  File.write(file.path, Legion::JSON.dump({ extensions: { mesh: later, other: { active: false } } }))
  Legion::Settings.reload!
  raise 'sibling changed' unless Legion::Settings[:extensions][:other][:active] == false
  raise 'reload discarded defaults' unless profile.default_profile[:tone] == :professional

  updated = profile.normalize_preference(domain: :tone, value: :casual, source: :observation)
  raise 'reload ignored weights' unless (updated[:confidence] - 0.35).abs < Float::EPSILON
  raise 'client retained stale identity' unless client.heartbeat(agent_id: 'second')[:alive]
  raise 'explicit empty list lost' unless client.find_agents(capability: :search)[:agents] == ['first']

  task = client.request_task(from: 'first', to: 'second', task: 'test', payload: {})
  raise 'partial routing missed hop default' unless task[:success]
  raise 'zero history limit lost' unless client.mesh_status[:message_count].zero?
  raise 'zero task timeout lost' unless client.expire_pending_tasks[:expired_ids] == [task[:correlation_id]]

  Legion::Settings.load(config_file: file.path, force: true)
  raise 'forced load discarded defaults' unless client.query_preferences(target_agent_id: 'peer')[:profile][:format] == :structured
end
