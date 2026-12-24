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
            response, now = @source.page(checkpoint: checkpoint)
            advanced = checkpoint.dup
            order = checkpoint[:prefer_pulls] ? %i[pulls issues] : %i[issues pulls]
            order.each do |kind|
              stream = checkpoint.fetch(kind, {})
              event, advanced[kind] = advance(kind: kind, stream: stream, page: response.fetch(kind.to_s), now: now)
              next unless event

              advanced[:prefer_pulls] = kind == :issues
              return [event, advanced]
            end
            [nil, advanced]
          end

          private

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
            return false unless eligible_author?(author: node['author'])
            return false if @policy.fetch(:excluded_changes).include?("#{@repository}##{node.fetch('number')}")
            return false if node.dig('labels', 'pageInfo', 'hasNextPage') != false

            material = [node.fetch('title'), node.fetch('body'), node.dig('author', 'login')]
            material.concat(node.dig('labels', 'nodes').map { |label| label.fetch('name') })
            if kind == :pulls
              return false unless node['files'] && node.dig('mergeCommit', 'oid')
              return false if node.fetch('headRefName').match?(%r{\A(?:claude|codex|dependabot|renovate|copilot|fleet)/}i)

              material << node.fetch('headRefName')
            end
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
            return result if issue

            head = node.fetch('headRefOid')
            result.merge(head_sha: head).merge(@source.evidence(number: number, head: head, merge: revision))
          end
        end
      end
    end
  end
end
