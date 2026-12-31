# frozen_string_literal: true

require 'sequel'
require 'legion/json'
require 'legion/json/helper'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Github
      module Data
        module Model
          # The task is the receipt. Keep only one pending change per source until
          # the host confirms it saved the exact result for that task.
          class GithubTechnicalFeed < Sequel::Model
            include Legion::Logging::Helper
            include Legion::JSON::Helper

            def checkpoint_for(task_id:, **)
              committed = self[:checkpoint] ? json_load(self[:checkpoint]) : {}
              return [committed, nil] unless self[:pending_task_id]

              pending = json_load(self[:pending])
              return [nil, pending.fetch(:event)] if self[:pending_task_id] == task_id

              task = Legion::Data::Model::Task.where(id: self[:pending_task_id]).first
              return [committed, nil] unless task
              return [nil, nil] unless Legion::Data::Model::Task::TERMINAL_STATUSES.include?(task[:status])
              return [committed, nil] unless task[:status] == 'task.completed'

              expected = { success: true, repository: self[:repository], events: [pending.fetch(:event)] }
              unless task[:results] && task[:tenant_id].to_s == self[:tenant_id] && json_load(task[:results]) == expected
                raise Legion::Extensions::Github::Error, 'GitHub source task completed without its matching technical receipt'
              end

              checkpoint = pending.fetch(:checkpoint)
              # An older receipt can still prove its scheduled position through
              # the completed task even when the checkpoint lacks this field.
              position = scheduled_occurrence(task: task)
              checkpoint[:occurrence] = position.slice(:schedule_id, :occurrence_id) if position
              [checkpoint, nil]
            end

            def scheduled_occurrence(task:, **)
              return unless task[:payload]

              payload = json_load(task[:payload])
              return unless payload.is_a?(Hash) && payload.key?(:occurrence_id)

              ids = payload.slice(:schedule_id, :occurrence_id)
              unless ids.size == 2 && ids.values.all? { |id| id.is_a?(Integer) && id.positive? }
                raise ArgumentError, 'scheduled GitHub collection requires positive schedule and occurrence IDs'
              end

              ids.merge(payload.slice(:overlap_policy))
            end

            # The statement observes the original task snapshot. Later task changes
            # remain the host outcome writer's responsibility; no lock/lease is held.
            def claim_current_source(expected_task:, checkpoint:, advanced:, event:, task_id:, **)
              raise ArgumentError, 'GitHub receipt claim requires the original task identity' unless expected_task.is_a?(Hash) && expected_task[:id] == task_id
              unless Legion::Data::Model::Task.db.equal?(self.class.db)
                raise Legion::Extensions::Github::Error, 'Scheduled GitHub tasks and feeds must share a database'
              end

              updates = claim_values(checkpoint: checkpoint, advanced: advanced, event: event, task_id: task_id)
              original = Legion::Data::Model::Task.where(expected_task)
              claimed = if new?
                          attributes = values.merge(updates)
                          selected = original.select(*attributes.map { |column, value| Sequel.as(value, column) })
                          inserted = self.class.select_all.insert_select(attributes.keys, selected)
                          raise Legion::Extensions::Github::Error, 'Native conditional GitHub receipt insertion is unavailable on this adapter' if inserted.nil?

                          inserted != false
                        else
                          self.class.where(id: id, generation: self[:generation]).where(original.exists).update(updates).positive?
                        end
              return { source_current: true, claimed: true } if claimed

              unclaimed_source(expected_task: expected_task, task_id: task_id)
            rescue Sequel::UniqueConstraintViolation => e
              handle_exception(e, level: :warn, operation: :claim_technical_feed, repository: self[:repository])
              raise e unless self.class.where(tenant_id: self[:tenant_id], repository: self[:repository]).any?

              unclaimed_source(expected_task: expected_task, task_id: task_id)
            end

            def unclaimed_source(expected_task:, task_id:, **)
              current = Legion::Data::Model::Task[task_id]
              unless current && current.values.slice(*expected_task.keys) == expected_task
                return { source_current: false, current_task: current&.values&.slice(:status, :cancelled_at) }
              end

              winning = self.class.where(tenant_id: self[:tenant_id], repository: self[:repository]).first
              _, matching = winning.checkpoint_for(task_id: task_id) if winning
              { source_current: true, claimed: false, event: matching }
            end

            def claim_values(checkpoint:, advanced:, event:, task_id:, **)
              { generation: self[:generation].to_i + 1, checkpoint: json_dump(event ? checkpoint : advanced),
                pending_task_id: event && task_id, pending: event && json_dump({ checkpoint: advanced, event: event }) }
            end

            # Optimistic claim after GitHub responds. No Data connection or
            # transaction is held during inference, network I/O or handoff.
            def claim(checkpoint:, advanced:, event:, task_id:, **)
              updates = claim_values(checkpoint: checkpoint, advanced: advanced, event: event, task_id: task_id)
              if new?
                self.class.create(values.merge(updates))
              else
                return false unless self.class.where(id: id, generation: self[:generation]).update(updates).positive?
              end
              true
            rescue Sequel::UniqueConstraintViolation => e
              handle_exception(e, level: :warn, operation: :claim_technical_feed, repository: self[:repository])
              false
            end
          end
        end
      end
    end
  end
end
