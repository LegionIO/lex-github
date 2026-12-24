# frozen_string_literal: true

module Legion
  module Extensions
    module Github
      module Helpers
        # The check history describes one pull request. Several failed commits
        # in the same series cannot become independent training cases.
        class CheckHistory
          # Technical evidence IDs and labels share the evaluator's wire limit.
          IDENTIFIER_BYTES = 256

          def initialize(policy:, **)
            @limit = policy.fetch(:history_episodes)
          end

          def evaluate(pull:, head:, **)
            commits = pull.fetch('commits')
            nodes = commits.fetch('nodes')
            @merged_at = pull.fetch('mergedAt')
            @truncated = commits.dig('pageInfo', 'hasPreviousPage') != false || nodes.size < commits.fetch('totalCount')
            current = nodes.dig(-1, 'commit', 'oid') == head
            @incomplete = !current
            @open = {}
            @episodes = []
            seen = {}
            latest = nil
            nodes.each do |node|
              commit = node.fetch('commit')
              sha = commit.fetch('oid')
              latest = seen.key?(sha) ? nil : eligible_checks(commit: commit)
              seen[sha] = true
              observe(runs: latest, sha: sha)
            end
            episodes = @episodes.sort_by do |episode|
              [episode[:failures].size, episode[:failures].last[:completed_at], episode[:workflow_id], episode[:check_name]]
            end.reverse.first(@limit)
            history = { total: commits.fetch('totalCount'), examined: nodes.size, truncated: @truncated || @episodes.size > @limit,
                        incomplete: @incomplete, episodes: episodes }
            { check_history: history, checks: current ? check_totals(runs: latest) : nil }.compact
          end

          private

          def check_totals(runs:, **)
            return unless runs&.all? { |run| run['status'] == 'COMPLETED' && run['conclusion'] }

            counts = { passed: 0, failed: 0, pending: 0, skipped: 0 }
            runs.each do |run|
              case run.fetch('conclusion')
              when 'SUCCESS' then counts[:passed] += 1
              when 'FAILURE', 'TIMED_OUT' then counts[:failed] += 1
              when 'SKIPPED', 'NEUTRAL' then counts[:skipped] += 1
              else return nil
              end
            end
            counts if counts[:passed].positive? || counts[:failed].positive?
          end

          def eligible_checks(commit:, **)
            data = commit.dig('statusCheckRollup', 'contexts')
            return unless data

            if data.dig('pageInfo', 'hasNextPage') != false
              @truncated = true
              return
            end
            required = data.fetch('nodes').select { |check| check.fetch('isRequired') == true }
            return unless required.all? { |check| check['__typename'] == 'CheckRun' && check.dig('checkSuite', 'commit', 'oid') == commit['oid'] }
            return unless required.all? { |run| run.dig('checkSuite', 'workflowRun', 'event') }

            runs = required.select { |run| run.dig('checkSuite', 'workflowRun', 'event') == 'pull_request' }
            return if runs.empty? || runs.uniq { |run| run.fetch('name') }.size != runs.size

            runs
          end

          # A gap interrupts continuity. Recovery requires a later success of
          # the same workflow and check on a different commit before merge.
          def observe(runs:, sha:, **)
            @incomplete = true unless runs
            observed = {}
            Array(runs).each do |run|
              workflow = run.dig('checkSuite', 'workflowRun', 'workflow', 'id')
              name = run.fetch('name')
              time = run['completedAt']
              unless identifier?(value: workflow) && identifier?(value: name) && time && time <= @merged_at && run['status'] == 'COMPLETED'
                @incomplete = true
                next
              end

              key = [workflow, name]
              observed[key] = true
              record(key: key, sha: sha, at: time, conclusion: run['conclusion'])
            end
            (@open.keys - observed.keys).each do |key|
              @incomplete = true
              @open.delete(key)
            end
          end

          def identifier?(value:, **)
            value.is_a?(String) && value.bytesize.between?(1, IDENTIFIER_BYTES) && value.valid_encoding? && !value.match?(/[[:cntrl:]]/)
          end

          def record(key:, sha:, at:, conclusion:, **)
            case conclusion
            when 'FAILURE', 'TIMED_OUT'
              unless @open[key]
                @open[key] = { workflow_id: key.first, check_name: key.last, failures: [], recovery: nil }
                @episodes << @open[key]
              end
              @open[key][:failures] << { sha: sha, completed_at: at, conclusion: conclusion }
            when 'SUCCESS'
              episode = @open[key]
              return unless episode && episode[:failures].all? { |failure| failure[:completed_at] < at }

              @open.delete(key)
              episode[:recovery] = { sha: sha, completed_at: at }
            else
              @incomplete = true if @open.delete(key)
            end
          end
        end
      end
    end
  end
end
