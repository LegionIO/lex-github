# frozen_string_literal: true

require 'legion/extensions/github/helpers/technical_poll'
require 'legion/extensions/github/helpers/collector_recovery'

module Legion
  module Extensions
    module Github
      module Runners
        module TechnicalEvents
          include Legion::Extensions::Helpers::Lex
          include Legion::Extensions::Github::Helpers::TechnicalPoll
          include Legion::Extensions::Github::Helpers::CollectorRecovery
          extend Legion::Extensions::Definitions

          definition :collect,
                     desc: 'Collect one public technical revision from an explicitly tracked GitHub repository.',
                     remote_invocable: true, mcp_exposed: false, conditional_skip: :queued,
                     inputs: { repository: { type: :string, required: true } },
                     outputs: { success: { type: :boolean, persist: true }, repository: { type: :string, persist: true },
                                events: { type: :array, persist: true }, status: { type: :string }, reason: { type: :string },
                                skip_if_queued: { type: :boolean } }

          definition :recover_collectors,
                     desc: 'Reconcile bounded original collector intents through native Scheduler receipts.',
                     remote_invocable: true, mcp_exposed: false,
                     inputs: { limit: { type: :integer, required: false } },
                     outputs: { success: { type: :boolean }, status: { type: :symbol }, inspected: { type: :integer },
                                recovered: { type: :integer }, operations: { type: :array }, reason: { type: :symbol } }

          def recover_collectors(limit: settings[:collector_recovery][:batch_size], **)
            recover_collector_intents(limit: limit)
          end

          def collect(repository:, task_id: nil, **)
            policy = settings.fetch(:technical_events)
            revision = next_revision(repository: repository, task_id: task_id, policy: policy)
            event = revision[:event]
            unless event
              reason = revision.fetch(:reason)
              status = revision.fetch(:status, 'task.skipped')
              log.debug "collect task_id=#{task_id} status=#{status} reason=#{reason}"
              return { success: status == 'task.skipped', status: status, events: [], reason: reason, **revision.slice(:skip_if_queued) }
            end

            log.info "collect event=#{event.fetch(:event_id)}"
            { success: true, repository: repository, events: [event] }
          end
        end
      end
    end
  end
end
