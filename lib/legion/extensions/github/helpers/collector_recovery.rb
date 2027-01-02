# frozen_string_literal: true

require 'sequel'
require 'legion/json'

module Legion
  module Extensions
    module Github
      module Helpers
        # Classify retained GitHub source receipts without taking ownership of
        # Scheduler occurrence mechanics or fabricating a replacement task.
        module CollectorRecovery
          COLLECTOR_NAMESPACE = 'Legion::Extensions::Github::Runners::TechnicalEvents'
          HELD_DISPOSITIONS = %i[held unsubmitted].freeze

          def recover_collector_intents(limit:, **)
            policy = collector_recovery_settings(limit: limit)
            result = { success: true, status: :held, inspected: 0, recovered: 0, operations: [] }
            return result.merge(status: :disabled) unless policy[:enabled] == true && settings[:technical_events][:enabled] == true
            return result.merge(success: false, reason: :data_unavailable) unless data_connected?

            operations = result[:operations]
            collector_readers
            now = Time.now
            scheduler = collector_scheduler_client
            collector_pending_feeds(limit: policy[:batch_size]).each_with_object(operations) do |feed, retained|
              retained << collector_classify_pending_feed(feed: feed, scheduler: scheduler)
            end
            remaining = policy[:batch_size] - operations.size
            if remaining.positive?
              operations.concat(collector_stalled_intents(policy: policy, now: now, limit: remaining,
                                                          seen: operations.filter_map { |row| row[:task_id] }, scheduler: scheduler))
            end
            result.merge(inspected: operations.size, recovered: operations.count { |row| row[:disposition] == :dispatched },
                         operations: operations, reason: collector_result_reason(operations: operations))
          rescue LoadError, Sequel::Error => e
            handle_exception(e, level: :warn, operation: :inspect_collector_recovery)
            operations ||= []
            { success: false, status: :held, inspected: operations.size, recovered: operations.count { |row| row[:disposition] == :dispatched },
              operations: operations, reason: :collector_schema_unavailable }
          end

          def collector_recovery_settings(limit:, **)
            raise ArgumentError, 'collector recovery limit must be a positive integer' unless limit.is_a?(Integer) && limit.positive?

            policy = settings[:collector_recovery]
            %i[grace_seconds max_age_seconds batch_size].each do |key|
              value = policy.fetch(key)
              raise ArgumentError, "collector_recovery.#{key} must be a positive integer" unless value.is_a?(Integer) && value.positive?
            end
            raise ArgumentError, 'collector recovery window must exceed grace' unless policy[:max_age_seconds] > policy[:grace_seconds]

            policy.merge(batch_size: [limit, policy[:batch_size]].min)
          end

          def collector_readers(**)
            require 'legion/extensions/github/data/models/github_technical_feed'
            [Legion::Data::Model::Task, Legion::Extensions::Github::Data::Model::GithubTechnicalFeed].each do |model|
              Legion::Data::Models.validate_shared_binding!(model: model)
            end
          end

          def collector_pending_feeds(limit:, **)
            Legion::Extensions::Github::Data::Model::GithubTechnicalFeed.exclude(pending_task_id: nil).order(:id).limit(limit).all
          end

          def collector_classify_pending_feed(feed:, scheduler: nil, **)
            result = { repository: feed[:repository], task_id: feed[:pending_task_id] }
            task = Legion::Data::Model::Task[feed[:pending_task_id]]
            return result.merge(disposition: :unknown, reason: :original_identity_unavailable) unless collector_pending_task?(task: task, feed: feed)
            if Legion::Data::Model::Task::TERMINAL_STATUSES.include?(task[:status]) && task[:status] != 'task.completed'
              return result.merge(disposition: :unknown,
                                  reason:      :pending_source_terminal)
            end
            return collector_resume_original(task: task, result: result, scheduler: scheduler) unless task[:status] == 'task.completed'

            checkpoint, = feed.checkpoint_for(task_id: nil)
            return result.merge(disposition: :unknown, reason: :source_receipt_unavailable) unless checkpoint.is_a?(Hash)

            result.merge(disposition: :acknowledged, reason: :source_receipt_committed)
          rescue Legion::Extensions::Github::Error, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :classify_collector_feed, task_id: feed[:pending_task_id])
            result.merge(disposition: :unknown, reason: :source_receipt_invalid)
          end

          def collector_pending_task?(task:, feed:, **)
            return false unless task && task[:id] == feed[:pending_task_id] && task[:tenant_id].to_s == feed[:tenant_id]

            args = collector_json(value: task[:function_args])
            args && args[:repository] == feed[:repository] && collector_source_task?(task: task, args: args)
          end

          def collector_stalled_intents(policy:, now:, limit:, seen:, scheduler: nil, **)
            function_ids = collector_function_ids
            return [] if function_ids.empty?

            window = (now - policy[:max_age_seconds])..(now - policy[:grace_seconds])
            tasks = Legion::Data::Model::Task.where(function_id: function_ids, status: 'task.queued', cancelled_at: nil, parent_id: nil)
                                             .where(created: window).order(:created, :id).limit(limit).all
            eligible = tasks.filter_map do |task|
              next if seen.include?(task.id)
              next unless collector_untouched_task?(task: task.values)

              args = collector_json(value: task[:function_args])
              envelope = collector_json(value: task[:payload])
              next unless args && collector_source_task?(task: task, args: args)
              next unless collector_scheduled_origin?(task: task, envelope: envelope)
              next if collector_saved_reply_for?(task: task.values)

              [task, args]
            end
            eligible.map do |task, args|
              collector_resume_original(task: task, result: { task_id: task.id, repository: args[:repository] }, scheduler: scheduler)
            end
          end

          def collector_scheduler_client(**)
            # Optional native receiver added in Scheduler 0.4.12. A standalone
            # collector never loads or activates an unselected Scheduler.
            selected = Gem.loaded_specs['lex-scheduler']
            return unless selected && selected.version >= Gem::Version.new('0.4.12')

            require 'legion/extensions/scheduler/client'
            Legion::Extensions::Scheduler::Client.new
          rescue LoadError => e
            handle_exception(e, level: :warn, operation: :load_collector_scheduler)
            nil
          end

          def collector_resume_original(task:, result:, scheduler:, **)
            unavailable = result.merge(disposition: :held, reason: :retained_root_resume_unavailable)
            return unavailable unless scheduler

            envelope = collector_json(value: task[:payload])
            return unavailable unless collector_scheduled_origin?(task: task, envelope: envelope)

            scope = Legion::Settings[:data]
            return result.merge(disposition: :held, reason: :tenant_scope_unavailable) unless scope.key?(:tenant_id)
            unless task[:tenant_id] == scope[:tenant_id] && envelope.key?(:tenant_id) && envelope[:tenant_id] == task[:tenant_id]
              return result.merge(disposition: :held, reason: :tenant_scope_mismatch)
            end

            receipt = scheduler.resume_occurrence(task_id: task.id, expected_payload: task[:payload])
            expected = { task_id: task.id, schedule_id: envelope[:schedule_id], occurrence_id: envelope[:occurrence_id] }
            unless collector_submission_receipt?(receipt: receipt, expected: expected)
              return result.merge(disposition: :unknown, reason: :recovery_receipt_invalid)
            end

            result.merge(disposition: receipt[:status], reason: receipt[:reason], submission: receipt)
          rescue Legion::Transport::PublishRejected, Sequel::Error => e
            handle_exception(e, level: :warn, operation: :resume_collector_source, task_id: task.id)
            result.merge(disposition: :unknown, reason: :publication_unverified)
          end

          def collector_submission_receipt?(receipt:, expected:, **)
            return false unless receipt.is_a?(Hash) && %i[dispatched accepted unknown held].include?(receipt[:status])

            published = %i[dispatched accepted].include?(receipt[:status])
            return false unless receipt[:success] == published
            return false unless expected.all? { |key, value| receipt.key?(key) ? receipt[key] == value : !published }

            !published || (receipt[:occurrence_key].is_a?(String) && !receipt[:occurrence_key].empty?)
          end

          def collector_function_ids(**)
            runners = Legion::Data::Model::Runner.where(namespace: COLLECTOR_NAMESPACE).select(:id)
            Legion::Data::Model::Function.where(runner_id: runners, name: 'collect').select_map(:id)
          end

          def collector_source_task?(task:, args:, **)
            function = task.function
            runner = function&.runner
            owner = runner&.extension
            return false unless function && runner && owner

            actual = [function[:name], runner[:namespace], runner[:routing_key], owner[:exchange], owner[:name], owner[:namespace]]
            expected = ['collect', COLLECTOR_NAMESPACE, 'lex.github.runners.technical_events', 'lex.github', 'github', 'Legion::Extensions::Github']
            actual == expected && args[:repository].is_a?(String) &&
              Legion::Extensions::Github.technical_repositories(policy: settings[:technical_events]).include?(args[:repository])
          end

          def collector_scheduled_origin?(task:, envelope:, **)
            return false unless envelope.is_a?(Hash) && envelope[:function_id] == task[:function_id]
            return false unless envelope.values_at(:runner_class, :function) == [COLLECTOR_NAMESPACE, 'collect']

            envelope.values_at(:schedule_id, :occurrence_id).all? { |id| id.is_a?(Integer) && id.positive? }
          end

          def collector_result_reason(operations:, **)
            return :retained_root_resume_unavailable if operations.any? { |operation| HELD_DISPOSITIONS.include?(operation[:disposition]) }
            return :recovery_identity_unknown if operations.any? { |operation| operation[:disposition] == :unknown }

            return :original_source_dispatched if operations.any? { |operation| operation[:disposition] == :dispatched }
            return :original_publication_retained if operations.any? { |operation| operation[:disposition] == :accepted }

            :no_pending_recovery
          end

          def collector_untouched_task?(task:, **)
            task[:status] == 'task.queued' && task.values_at(:updated, :cancelled_at, :results, :parent_id, :master_id, :relationship_id, :worker_id,
                                                             :task_delay, :idempotency_key, :attempt_id, :execution_token, :completed_at).all?(&:nil?)
          end

          def collector_saved_reply_for?(task:, **)
            args = collector_json(value: task[:function_args])
            return false unless args && args[:repository].is_a?(String)

            feed = Legion::Extensions::Github::Data::Model::GithubTechnicalFeed.where(tenant_id:  task[:tenant_id].to_s,
                                                                                      repository: args[:repository]).first
            !feed.nil? && feed[:pending_task_id] == task[:id]
          end

          def collector_json(value:, **)
            return value if value.is_a?(Hash)
            return unless value.is_a?(String)

            parsed = json_load(value)
            parsed if parsed.is_a?(Hash)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :read_collector_recovery_receipt)
            nil
          end
        end
      end
    end
  end
end
