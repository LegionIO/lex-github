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
                     remote_invocable: true, mcp_exposed: false,
                     inputs: { repository: { type: :string, required: true } },
                     outputs: { success: { type: :boolean, persist: true }, repository: { type: :string, persist: true },
                                events: { type: :array, persist: true }, status: { type: :string }, reason: { type: :string } }

          def collect(repository:, task_id: nil, **)
            policy = settings.fetch(:technical_events)
            revision = next_revision(repository: repository, task_id: task_id, policy: policy)
            event = revision[:event]
            unless event
              reason = revision.fetch(:reason)
              log.debug "collect skipped reason=#{reason}"
              return { success: true, status: 'task.skipped', events: [], reason: reason }
            end

            log.info "collect event=#{event.fetch(:event_id)}"
            { success: true, repository: repository, events: [event] }
          end

          private

          def next_revision(repository:, task_id:, policy:, **)
            return { reason: :disabled } unless policy[:enabled] == true
            return { reason: :untracked_repository } unless Legion::Extensions::Github.technical_repositories(policy: policy).include?(repository)

            validate_limits!(policy: policy)
            task = source_task(task_id: task_id, repository: repository)
            return { reason: :untracked_task } unless task

            scope = { tenant_id: task[:tenant_id].to_s, repository: repository }
            model = Legion::Data::Model::Github::GithubTechnicalFeed
            feed = model.where(scope).first || model.new(scope)
            checkpoint, replay = feed.checkpoint_for(task_id: task[:id])
            return { event: replay, reason: :in_progress } unless checkpoint

            # Use the registered task's envelope, never schedule IDs supplied
            # as runner arguments. A delayed poll cannot consume a later item.
            position = feed.scheduled_occurrence(task: task)
            return { reason: :superseded } if superseded?(previous: checkpoint[:occurrence], position: position)
            return { reason: :superseded } if position&.[](:overlap_policy) == 'allow_one_stale' && !mark_running?(task: task)

            source = Legion::Extensions::Github::Helpers::TechnicalChanges.new(repository: repository, policy: policy)
            event, advanced = source.collect(checkpoint: checkpoint)
            advanced[:occurrence] = position.slice(:schedule_id, :occurrence_id) if position
            unless feed.claim(checkpoint: checkpoint, advanced: advanced, event: event, task_id: task[:id])
              _, matching = model.where(scope).first.checkpoint_for(task_id: task[:id])
              return { event: matching, reason: :superseded }
            end
            { event: event, reason: :no_changes }
          end

          def superseded?(previous:, position:, **)
            previous && position && previous[:schedule_id] == position[:schedule_id] && previous[:occurrence_id] >= position[:occurrence_id]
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

          def validate_limits!(policy:, **)
            size = policy.fetch(:page_size)
            pages = policy.fetch(:file_pages)
            timeout = policy.fetch(:timeout_seconds)
            delay = policy.fetch(:check_delay_seconds)
            refresh = policy.fetch(:refresh_every)
            raise ArgumentError, 'technical_events.refresh_every must be at least two' unless refresh.is_a?(Integer) && refresh >= 2

            %i[history_commits history_episodes].each do |key|
              limit = policy.fetch(key)
              raise ArgumentError, "technical_events.#{key} must be an integer in 1..100" unless limit.is_a?(Integer) && limit.between?(1, 100)
            end
            raise ArgumentError, 'technical_events.page_size must be an integer in 1..100' unless size.is_a?(Integer) && size.between?(1, 100)
            raise ArgumentError, 'technical_events.file_pages must be positive' unless pages.is_a?(Integer) && pages.positive?
            raise ArgumentError, 'technical_events.timeout_seconds must be positive' unless timeout.is_a?(Integer) && timeout.positive?
            raise ArgumentError, 'technical_events.check_delay_seconds must be nonnegative' unless delay.is_a?(Integer) && !delay.negative?
          end
        end
      end
    end
  end
end
