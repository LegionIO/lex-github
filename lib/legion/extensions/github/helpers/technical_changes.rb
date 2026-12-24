# frozen_string_literal: true

require 'legion/extensions/github/settings'
require 'legion/extensions/github/helpers/technical_source'

module Legion
  module Extensions
    module Github
      module Helpers
        class TechnicalChanges
          def initialize(repository:, policy:, **)
            @repository = repository
            @policy = policy
            @source = Legion::Extensions::Github::Helpers::TechnicalSource.new(repository: repository, policy: policy)
          end

          # Alternate streams so neither a busy issue queue nor a PR backlog can
          # starve the other. One scheduled task owns at most one event.
          def collect(checkpoint:, **)
            count = checkpoint.fetch(:polls, 0) + 1
            refresh = count >= @policy.fetch(:refresh_every)
            streams = checkpoint.slice(:issues, :pulls)
            streams.transform_values! { |stream| newest(stream: stream) } if refresh

            response, now = @source.page(checkpoint: streams)
            advanced = checkpoint.merge(polls: refresh ? 0 : count)
            preference = refresh ? :newest_pulls : :prefer_pulls
            order = checkpoint[preference] ? %i[pulls issues] : %i[issues pulls]
            order.each do |kind|
              event, position = advance(kind: kind, stream: streams.fetch(kind, {}), page: response.fetch(kind.to_s), now: now)
              advanced[kind] = progress(previous: checkpoint[kind], position: position, refresh: refresh)
              next unless event

              advanced[preference] = kind == :issues
              return [event, advanced]
            end
            [nil, advanced]
          end

          private

          # While a long scan is open, reserve periodic polls for work above
          # its upper boundary. Each stream needs just two non-overlapping
          # ranges. When the older range finishes, promote the recent cursor.
          def newest(stream:, **)
            return stream unless stream[:after]

            stream.fetch(:recent) { { since: stream.fetch(:before) } }
          end

          def progress(previous:, position:, refresh:, **)
            return position unless previous&.key?(:after)
            return previous.merge(recent: position) if refresh
            return position unless previous.key?(:recent)

            position[:after] ? position.merge(recent: previous[:recent]) : previous[:recent]
          end

          # Scan newest first, holding the server-time upper boundary across
          # pages. The next scan includes that second. PR updates after a merge
          # never manufacture a new revision for the same merge commit.
          def advance(kind:, stream:, page:, now:, **)
            delay = kind == :pulls ? @policy.fetch(:check_delay_seconds) : 0
            since = stream[:since]
            before = stream.fetch(:before) { [since, (now - delay).utc.iso8601].compact.max }
            finished = { since: before }
            edges = page.fetch('edges')
            more = page.fetch('pageInfo').fetch('hasNextPage')
            position = finished
            edges.each_with_index do |edge, index|
              node = edge.fetch('node')
              return [nil, finished] if since && node.fetch('updatedAt') < since

              position = if more || index + 1 < edges.size
                           { since: since, before: before, after: edge.fetch('cursor') }
                         else
                           finished
                         end
              time = node.fetch(kind == :issues ? 'updatedAt' : 'mergedAt')
              next unless (since...before).cover?(time)
              next unless eligible?(node: node, kind: kind)

              if kind == :pulls && !@source.independent_files?(node: node)
                # One multi-page review per task. Leave the next PR for a
                # fresh task, even when the file check rejected this one.
                return [nil, position] if node.dig('files', 'pageInfo', 'hasNextPage')

                next
              end

              return [event(node: node, kind: kind, occurred_at: time), position]
            end
            [nil, position]
          end

          def eligible?(node:, kind:, **)
            return false unless node.fetch('state') == (kind == :pulls ? 'MERGED' : 'OPEN')
            return false unless independent?(node: node)
            return true if kind == :issues
            return false unless node['files'] && node.dig('mergeCommit', 'oid')

            branch = node.fetch('headRefName')
            !branch.match?(%r{\A(?:claude|codex|dependabot|renovate|copilot|fleet)/}i) && !branch.match?(Legion::Extensions::Github::SELF_WORK)
          end

          def independent?(node:, **)
            return false unless eligible_author?(author: node['author'])
            return false if @policy.fetch(:excluded_changes).include?("#{@repository}##{node.fetch('number')}")
            return false if node.dig('labels', 'pageInfo', 'hasNextPage') != false

            material = [node.fetch('title'), node.fetch('body'), node.dig('author', 'login')]
            material.concat(node.dig('labels', 'nodes').map { |label| label.fetch('name') })
            material.none? { |value| value.match?(Legion::Extensions::Github::SELF_WORK) }
          end

          def eligible_author?(author:, **)
            return false unless author && author['__typename'] == 'User'

            login = author.fetch('login')
            return false if login.empty? || login.match?(/\[bot\]|[-_]bot\z/i)

            @policy.fetch(:excluded_authors).none? { |name| name.casecmp?(login) }
          end

          def event(node:, kind:, occurred_at:, **)
            issue = kind == :issues
            number = node.fetch('number')
            source_id = "github:#{@repository}:#{issue ? 'issue' : 'pull'}:#{number}"
            revision = issue ? occurred_at : node.dig('mergeCommit', 'oid')
            result = {
              source: 'github', repository: @repository, number: number, title: node.fetch('title'),
              kind: issue ? 'open_issue' : 'merged_pull_request', state: node.fetch('state'),
              author: node.dig('author', 'login'), author_association: node.fetch('authorAssociation'),
              url: "https://github.com/#{@repository}/#{issue ? 'issues' : 'pull'}/#{number}",
              source_id: source_id, revision: revision, event_id: "#{source_id}:#{revision}", occurred_at: occurred_at
            }
            if issue
              return result.merge(created_at: node.fetch('createdAt'), state_reason: node['stateReason'],
                                  reopened_at: node.dig('timelineItems', 'nodes', -1, 'createdAt'))
            end

            head = node.fetch('headRefOid')
            evidence = @source.evidence(number: number, head: head, merge: revision) { |related| independent?(node: related) }
            result.merge(head_sha: head).merge(evidence) if evidence
          end
        end
      end
    end
  end
end
