# frozen_string_literal: true

require 'legion/extensions/github/helpers/technical_changes'

module Legion
  module Extensions
    module Github
      module Helpers
        module TechnicalPoll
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
            claim_collected_revision(task: task, position: position, feed: feed, checkpoint: checkpoint, advanced: advanced, event: event)
          end

          def claim_collected_revision(task:, position:, feed:, checkpoint:, advanced:, event:, **)
            if position
              expected = task.values.slice(:id, :function_id, :function_args, :payload, :tenant_id, :parent_id, :master_id, :relationship_id, :worker_id,
                                           :execution_token, :attempt_id, :cancelled_at, :status, :results)
              expected[:status] = 'task.running' if position[:overlap_policy] == 'allow_one_stale'
              claimed = feed.claim_current_source(expected_task: expected, checkpoint: checkpoint, advanced: advanced, event: event, task_id: task[:id])
              return { reason: :superseded, **declined_poll(task: claimed[:current_task]) } unless claimed[:source_current]
              return { event: event, reason: :no_changes } if claimed[:claimed]

              return { event: claimed[:event], reason: :superseded }
            end

            return { event: event, reason: :no_changes } if feed.claim(checkpoint: checkpoint, advanced: advanced, event: event, task_id: task[:id])

            _, matching = Legion::Data::Model::Github::GithubTechnicalFeed.where(tenant_id:  task[:tenant_id].to_s,
                                                                                 repository: feed[:repository]).first.checkpoint_for(task_id: task[:id])
            { event: matching, reason: :superseded }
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
