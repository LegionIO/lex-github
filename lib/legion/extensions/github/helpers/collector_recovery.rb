# frozen_string_literal: true

require 'sequel'
require 'legion/json'

module Legion
  module Extensions
    module Github
      module Helpers
        # Read retained collection intents. Scheduler remains the executing
        # recovery owner until native submission can retain the original root.
        module CollectorRecovery
          COLLECTOR_NAMESPACE = 'Legion::Extensions::Github::Runners::TechnicalEvents'

          def recover_collector_intents(limit:, **)
            policy = collector_recovery_settings(limit: limit)
            result = { success: true, status: :held, inspected: 0, recovered: 0, operations: [] }
            return result.merge(status: :disabled) unless policy[:enabled] == true && settings[:technical_events][:enabled] == true
            return result.merge(success: false, reason: :data_unavailable) unless data_connected?

            collector_readers
            now = Time.now
            records = collector_resolve_incomplete(limit: policy[:batch_size], now: now, grace: policy[:grace_seconds])
            operations = records.map { |admission| collector_classify_admission(admission: admission) }
            remaining = policy[:batch_size] - operations.size
            if remaining.positive?
              published = Legion::Extensions::Scheduler::Data::Model::ScheduleCollectorRecovery.where(status: 'published')
                                                                                               .order(:id).limit(remaining).all
              operations.concat(published.map { |admission| collector_classify_admission(admission: admission) })
            end
            remaining = policy[:batch_size] - operations.size
            if remaining.positive?
              operations.concat(collector_stalled_intents(policy: policy, now: now, limit: remaining,
                                                          seen: operations.map { |row| row[:task_id] }))
            end
            result.merge(inspected: operations.size, operations: operations, reason: :native_recovery_submission_unavailable)
          rescue LoadError, Sequel::Error => e
            handle_exception(e, level: :warn, operation: :inspect_collector_recovery)
            { success: false, status: :held, inspected: 0, recovered: 0, operations: [], reason: :collector_schema_unavailable }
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
            gem 'lex-scheduler', '>= 0.4.7'
            require 'legion/extensions/scheduler/data/models/schedule'
            require 'legion/extensions/scheduler/data/models/schedule_occurrence'
            require 'legion/extensions/scheduler/data/models/schedule_collector_recovery'
            require 'legion/extensions/github/data/models/github_technical_feed'
            [Legion::Data::Model::Task, Legion::Extensions::Scheduler::Data::Model::Schedule,
             Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence,
             Legion::Extensions::Scheduler::Data::Model::ScheduleCollectorRecovery,
             Legion::Extensions::Github::Data::Model::GithubTechnicalFeed].each do |model|
              Legion::Data::Models.validate_shared_binding!(model: model)
            end
          end

          def collector_resolve_incomplete(limit:, now:, grace:, **)
            Legion::Extensions::Scheduler::Data::Model::ScheduleCollectorRecovery
              .where(status: %w[admitted publishing unknown]).where(Sequel[:admitted_at] <= now - grace).order(:id).limit(limit).all
          end

          def collector_classify_admission(admission:, **)
            result = admission.values.slice(:task_id, :schedule_id, :occurrence_id).merge(admission_id: admission.id)
            task = Legion::Data::Model::Task[admission[:task_id]]
            occurrence = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence[admission[:occurrence_id]]
            schedule = Legion::Extensions::Scheduler::Data::Model::Schedule[admission[:schedule_id]]
            receipt = collector_json(value: admission[:publication_result])
            result[:receipt] = receipt if receipt
            return result.merge(disposition: :unknown, reason: :original_identity_unavailable) unless task && occurrence && schedule
            unless collector_identity?(task: task, occurrence: occurrence, schedule: schedule, envelope: collector_json(value: admission[:envelope]),
                                       require_active: admission[:status] == 'admitted')
              return result.merge(disposition: :unknown, reason: :original_identity_unavailable)
            end
            unless collector_admission_identity?(task: task, admission: admission, occurrence: occurrence)
              return result.merge(disposition: :unknown, reason: :original_identity_conflict)
            end

            result.merge(collector_publication_disposition(admission: admission, task: task, receipt: receipt))
          end

          def collector_admission_identity?(task:, admission:, occurrence:, **)
            original = collector_json(value: admission[:original_task])
            original && %i[id function_id function_args tenant_id status].all? { |field| original.key?(field) } &&
              original.except(:status).all? { |field, value| task[field] == value } && task[:payload] == admission[:envelope] &&
              collector_original_occurrence?(admission: admission, occurrence: occurrence)
          end

          def collector_publication_disposition(admission:, task:, receipt:, **)
            return { disposition: :accepted } if admission[:status] == 'published' && receipt&.[](:accepted) == true
            if %w[publishing unknown].include?(admission[:status]) || admission[:publication_started_at] || receipt
              return { disposition: :unknown, reason: :publication_unknown }
            end
            return { disposition: :unknown, reason: :original_task_changed } unless collector_untouched_task?(task: task.values)

            disposition = collector_saved_reply_for?(task: task.values) ? :saved_reply : :unsubmitted
            { disposition: disposition, reason: :native_recovery_submission_unavailable }
          end

          def collector_stalled_intents(policy:, now:, limit:, seen:, **)
            runners = Legion::Data::Model::Runner.where(namespace: COLLECTOR_NAMESPACE).select(:id)
            functions = Legion::Data::Model::Function.where(runner_id: runners, name: 'collect').select(:id)
            schedules = Legion::Extensions::Scheduler::Data::Model::Schedule.where(function_id: functions, active: true,
                                                                                   overlap_policy: 'allow_one_stale').select(:id)
            window = (now - policy[:max_age_seconds])..(now - policy[:grace_seconds])
            slots = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.where(schedule_id: schedules, completed_at: nil)
                                                                                  .where(recorded_at: window)
                                                                                  .exclude(task_id: seen).order(:id).limit(limit)
            slots.filter_map do |occurrence|
              task = Legion::Data::Model::Task.where(id: occurrence[:task_id], status: 'task.queued', cancelled_at: nil, parent_id: nil).first
              next unless task && task[:created] >= now - policy[:max_age_seconds]
              next unless collector_untouched_task?(task: task.values)
              next if Legion::Extensions::Scheduler::Data::Model::ScheduleCollectorRecovery.where(task_id: task.id).any?

              schedule = Legion::Extensions::Scheduler::Data::Model::Schedule[occurrence[:schedule_id]]
              next unless collector_identity?(task: task, occurrence: occurrence, schedule: schedule, envelope: collector_json(value: task[:payload]))

              { task_id: task.id, schedule_id: schedule.id, occurrence_id: occurrence.id,
                disposition: collector_saved_reply_for?(task: task.values) ? :saved_reply : :unsubmitted,
                reason: :native_recovery_submission_unavailable }
            end
          end

          def collector_identity?(task:, occurrence:, schedule:, envelope:, require_active: true, **)
            collector_envelope_identity?(task: task, occurrence: occurrence, schedule: schedule, envelope: envelope, require_active: require_active) &&
              collector_registration?(task: task, envelope: envelope, require_active: require_active) &&
              collector_arguments?(task: task, schedule: schedule, envelope: envelope, require_active: require_active)
          end

          def collector_envelope_identity?(task:, occurrence:, schedule:, envelope:, require_active:, **)
            return false unless envelope.is_a?(Hash) && occurrence[:task_id] == task.id && occurrence[:schedule_id] == schedule.id
            return false unless envelope.values_at(:schedule_id, :occurrence_id) == [schedule.id, occurrence.id]
            return false unless envelope.values_at(:runner_class, :function, :function_id) == [COLLECTOR_NAMESPACE, 'collect', task[:function_id]]
            return true unless require_active

            schedule[:active] && schedule[:overlap_policy] == 'allow_one_stale' && envelope[:definition_version] == schedule[:definition_version] &&
              task[:function_id] == schedule[:function_id] && !schedule[:transformation] && !envelope.key?(:transformation)
          end

          def collector_registration?(task:, envelope:, require_active:, **)
            function = task.function
            runner = function&.runner
            owner = runner&.extension
            return false unless function && runner && owner

            actual = [function[:name], runner[:namespace], runner[:routing_key], owner[:exchange], owner[:name], owner[:namespace]]
            expected = ['collect', COLLECTOR_NAMESPACE, 'lex.github.runners.technical_events', 'lex.github', 'github', 'Legion::Extensions::Github']
            return false unless actual == expected
            return false unless [function, runner, owner].all? do |row|
              (!require_active || row[:active]) && (row[:tenant_id].nil? || row[:tenant_id] == task[:tenant_id])
            end

            route = "#{runner[:routing_key]}.collect"
            envelope.values_at(:routing_key, :runner_routing_key) == [route, route]
          end

          def collector_arguments?(task:, schedule:, envelope:, require_active:, **)
            args = collector_json(value: task[:function_args])
            return false unless args && args == envelope[:args]
            return false if require_active && args != collector_json(value: schedule[:payload])

            Legion::Extensions::Github.technical_repositories(policy: settings[:technical_events]).include?(args[:repository])
          end

          def collector_original_occurrence?(admission:, occurrence:, **)
            original = collector_json(value: admission[:original_occurrence])
            return false unless original && %i[slot_id slot_schedule_id].all? { |field| original.key?(field) }

            current = { slot_id: occurrence.id, slot_schedule_id: occurrence[:schedule_id], slot_occurrence_key: occurrence[:occurrence_key],
                        slot_scheduled_at: occurrence[:scheduled_at], slot_recorded_at: occurrence[:recorded_at] }
            current = json_load(json_dump(current))
            original.except(:slot_status, :slot_delivered_at).all? { |field, value| current[field] == value }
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
