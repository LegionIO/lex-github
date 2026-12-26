# frozen_string_literal: true

require 'legion/extensions/github/helpers/technical_changes'

module Legion
  module Extensions
    module Github
      module Runners
        module TechnicalEvents
          include Legion::Extensions::Helpers::Lex
          extend Legion::Extensions::Definitions

          definition :collect,
                     desc: 'Collect one public technical revision from an explicitly tracked GitHub repository.',
                     remote_invocable: true, mcp_exposed: false, conditional_skip: :queued,
                     inputs: { repository: { type: :string, required: true } },
                     outputs: { success: { type: :boolean, persist: true }, repository: { type: :string, persist: true },
                                events: { type: :array, persist: true }, status: { type: :string }, reason: { type: :string },
                                skip_if_queued: { type: :boolean } }

          def collect(repository:, task_id: nil, **)
            policy = settings.fetch(:technical_events)
            revision = next_revision(repository: repository, task_id: task_id, policy: policy)
            event = revision[:event]
            unless event
              reason = revision.fetch(:reason)
              status = revision.fetch(:status, 'task.skipped')
              log.debug "collect status=#{status} reason=#{reason}"
              return { success: status == 'task.skipped', status: status, events: [], reason: reason, **revision.slice(:skip_if_queued) }
            end

            log.info "collect event=#{event.fetch(:event_id)}"
            { success: true, repository: repository, events: [event] }
          end

          private

          def next_revision(repository:, task_id:, policy:, **)
            return { reason: :disabled } unless policy[:enabled] == true
            return { reason: :untracked_repository } unless Legion::Extensions::Github.technical_repositories(policy: policy).include?(repository)

            Legion::Extensions::Github::Helpers::TechnicalPolicy.validate_limits!(policy: policy)
            task = source_task(task_id: task_id, repository: repository)
            return { reason: :untracked_task, skip_if_queued: true } unless task

            scope = { tenant_id: task[:tenant_id].to_s, repository: repository }
            model = Legion::Data::Model::Github::GithubTechnicalFeed
            feed = model.where(scope).first || model.new(scope)
            checkpoint, replay = feed.checkpoint_for(task_id: task[:id])
            return { event: replay } if replay
            return { reason: :in_progress, **declined_poll(task: Legion::Data::Model::Task[task.id]) } unless checkpoint

            # Use the registered task's envelope, never schedule IDs supplied
            # as runner arguments. A delayed poll cannot consume a later item.
            position = feed.scheduled_occurrence(task: task)
            if superseded?(previous: checkpoint[:occurrence], position: position) ||
               (position&.[](:overlap_policy) == 'allow_one_stale' && !mark_running?(task: task))
              return { reason: :superseded, **declined_poll(task: Legion::Data::Model::Task[task.id]) }
            end

            source = Legion::Extensions::Github::Helpers::TechnicalChanges.new(repository: repository, policy: policy)
            event, advanced = source.collect(checkpoint: checkpoint)
            advanced[:occurrence] = position.slice(:schedule_id, :occurrence_id) if position
            with_current_source(task: task, position: position, feed: feed) do
              next { event: event, reason: :no_changes } if feed.claim(checkpoint: checkpoint, advanced: advanced, event: event, task_id: task[:id])

              _, matching = model.where(scope).first.checkpoint_for(task_id: task[:id])
              { event: matching, reason: :superseded }
            end
          end

          # The source read runs outside the transaction. A late response must
          # still belong to the same scheduled task when it claims the feed.
          def with_current_source(task:, position:, feed:, **)
            if position
              database = Legion::Data::Model::Task.db
              raise Legion::Extensions::Github::Error, 'Scheduled GitHub tasks and feeds must share a database' unless database.equal?(feed.class.db)

              expected = task.values.slice(:id, :function_id, :function_args, :payload, :tenant_id, :parent_id, :master_id, :relationship_id, :worker_id,
                                           :execution_token, :attempt_id, :cancelled_at, :status, :results)
              expected[:status] = 'task.running' if position[:overlap_policy] == 'allow_one_stale'
              options = database.database_type == :sqlite ? { mode: :immediate } : {}
              database.transaction(**options) do
                rows = Legion::Data::Model::Task.where(id: task.id)
                current = database.database_type == :postgres ? rows.for_no_key_update.first : rows.for_update.first
                next { reason: :superseded, **declined_poll(task: current) } unless current && current.values.slice(*expected.keys) == expected

                yield
              end
            else
              yield
            end
          end

          def superseded?(previous:, position:, **)
            previous && position && previous[:schedule_id] == position[:schedule_id] && previous[:occurrence_id] >= position[:occurrence_id]
          end

          # Runner persists the returned status. A delayed copy must not
          # terminate work that another delivery has already started.
          def declined_poll(task:, **)
            return { skip_if_queued: true } unless task && task[:status] == 'task.running' && !task[:cancelled_at]

            { status: 'task.running' }
          end

          # Only the opt-in schedule distinguishes an untouched queued delivery
          # from a slow read. Use the saved execution scope and verify the
          # durable state before starting network I/O.
          def mark_running?(task:, **)
            scope = task.values.slice(:execution_token, :attempt_id, :tenant_id)
            result = task_update(task.id, 'task.running', **scope)
            if result == true
              Legion::Data::Model::Task.where(id: task.id, function_id: task[:function_id], status: 'task.running', cancelled_at: nil, **scope).any?
            elsif result.is_a?(Hash) && result[:changed] == false
              false
            else
              raise Legion::Extensions::Github::Error, 'GitHub collection could not confirm the running task'
            end
          end

          def source_task(task_id:, repository:, **)
            return unless task_id && data_connected?

            task = Legion::Data::Model::Task.where(id: task_id).first
            return unless task && !task[:cancelled_at] && !Legion::Data::Model::Task::TERMINAL_STATUSES.include?(task[:status])
            return if task[:parent_id] || task[:relationship_id]
            return unless task.function&.name == 'collect' && task.function.runner.namespace == Legion::Extensions::Github::Runners::TechnicalEvents.name
            return unless task[:function_args] && json_load(task[:function_args])[:repository] == repository

            task
          end
        end
      end
    end
  end
end
