# frozen_string_literal: true

require 'sequel'
require 'legion/json'
require 'legion/json/helper'
require 'legion/logging/helper'

module Legion
  module Data
    module Model
      module Github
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

            [pending.fetch(:checkpoint), nil]
          end

          # Optimistic claim after GitHub responds. No Data connection or
          # transaction is held during inference, network I/O or handoff.
          def claim(checkpoint:, advanced:, event:, task_id:, **)
            updates = { generation: self[:generation].to_i + 1, checkpoint: json_dump(event ? checkpoint : advanced),
                        pending_task_id: event && task_id, pending: event && json_dump({ checkpoint: advanced, event: event }) }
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
