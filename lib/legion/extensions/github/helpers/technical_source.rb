# frozen_string_literal: true

require 'time'
require 'legion/json'
require 'legion/json/helper'
require 'legion/extensions/github/client'
require 'legion/extensions/github/errors'
require 'legion/extensions/github/helpers/check_history'
require 'legion/extensions/github/helpers/technical_policy'

module Legion
  module Extensions
    module Github
      module Helpers
        class TechnicalSource
          include Legion::JSON::Helper

          # GitHub accepts up to 100 nodes per connection. Truncated evidence
          # must never stand in for a complete file, label or check list.
          ISSUE_FIELDS = <<~GRAPHQL
            number title body state stateReason createdAt updatedAt author { __typename login } authorAssociation
            timelineItems(last:1, itemTypes:[REOPENED_EVENT]) { nodes { ... on ReopenedEvent { createdAt } } }
            labels(first:100) { nodes { name } pageInfo { hasNextPage } }
          GRAPHQL
          PULL_FIELDS = <<~GRAPHQL
            number title body state updatedAt author { __typename login } authorAssociation
            headRefName headRefOid mergedAt mergeCommit { oid } changedFiles
            labels(first:100) { nodes { name } pageInfo { hasNextPage } }
            files(first:100) { nodes { path } pageInfo { hasNextPage endCursor } }
          GRAPHQL
          PAGE = <<~GRAPHQL.freeze
            query Changes($owner:String!, $repo:String!, $size:Int!, $issues:String, $pulls:String) {
              repository(owner:$owner, name:$repo) {
                nameWithOwner visibility
                issues(first:$size, after:$issues, states:OPEN, orderBy:{field:UPDATED_AT,direction:DESC}) {
                  pageInfo { hasNextPage }
                  edges { cursor node {
                    #{ISSUE_FIELDS}
                  } }
                }
                pulls:pullRequests(first:$size, after:$pulls, states:MERGED, orderBy:{field:UPDATED_AT,direction:DESC}) {
                  pageInfo { hasNextPage }
                  edges { cursor node {
                    #{PULL_FIELDS}
                  } }
                }
              }
            }
          GRAPHQL

          # Only an explicit, local recheck supplies a stored issue or PR number.
          REVISION = <<~GRAPHQL.freeze
            query Origin($owner:String!, $repo:String!, $number:Int!, $issue:Boolean!) {
              repository(owner:$owner, name:$repo) {
                nameWithOwner visibility
                issue(number:$number) @include(if:$issue) { #{ISSUE_FIELDS} }
                pullRequest(number:$number) @skip(if:$issue) { #{PULL_FIELDS} }
              }
            }
          GRAPHQL

          FILES = <<~GRAPHQL
            query Paths($owner:String!, $repo:String!, $number:Int!, $after:String!) {
              repository(owner:$owner, name:$repo) {
                nameWithOwner visibility
                pullRequest(number:$number) {
                  headRefOid mergeCommit { oid } changedFiles
                  files(first:100, after:$after) { nodes { path } pageInfo { hasNextPage endCursor } }
                }
              }
            }
          GRAPHQL

          CHECKS = <<~GRAPHQL
            query Evidence($owner:String!, $repo:String!, $number:Int!, $depth:Int!) {
              repository(owner:$owner, name:$repo) {
                nameWithOwner visibility
                pullRequest(number:$number) {
                  headRefOid mergedAt mergeCommit { oid }
                  closingIssuesReferences(first:100) { nodes { id number repository { nameWithOwner } } pageInfo { hasNextPage } }
                  commits(last:$depth) { totalCount pageInfo { hasPreviousPage } nodes { commit {
                    oid message statusCheckRollup { contexts(first:100) {
                      pageInfo { hasNextPage } nodes {
                        __typename
                        ... on CheckRun {
                          isRequired(pullRequestNumber:$number) name status conclusion completedAt
                          checkSuite { commit { oid } workflowRun { event workflow { id } } }
                        }
                        ... on StatusContext { isRequired(pullRequestNumber:$number) }
                      }
                    } }
                  } } }
                }
              }
            }
          GRAPHQL

          # Resolve only previously identified links to this public repository.
          # Cross-repository references never fetch a title or description.
          LINKS = <<~GRAPHQL
            query Links($owner:String!, $repo:String!, $ids:[ID!]!) {
              repository(owner:$owner, name:$repo) { nameWithOwner visibility }
              nodes(ids:$ids) { ... on Issue {
                id number title body state stateReason createdAt closedAt author { __typename login }
                labels(first:100) { nodes { name } pageInfo { hasNextPage } }
                repository { nameWithOwner visibility }
                timelineItems(last:2, itemTypes:[CLOSED_EVENT,REOPENED_EVENT]) { nodes {
                  __typename
                  ... on ReopenedEvent { createdAt }
                  ... on ClosedEvent { createdAt closer {
                    __typename
                    ... on PullRequest { number mergeCommit { oid } repository { nameWithOwner } }
                    ... on Commit { oid repository { nameWithOwner } }
                  } }
                } }
              } }
            }
          GRAPHQL

          def initialize(repository:, policy:, **)
            @repository = repository
            @policy = policy
            @origin = Legion::Extensions::Github::Helpers::TechnicalPolicy.new(repository: repository, policy: policy)
            owner, repo = repository.split('/')
            @variables = { owner: owner, repo: repo }
            @connection = Legion::Extensions::Github::Client.new.connection(owner: owner, repo: repo, json_decoder: Legion::JSON)
          end

          def page(checkpoint:, **)
            variables = { size: @policy.fetch(:page_size), issues: checkpoint.dig(:issues, :after), pulls: checkpoint.dig(:pulls, :after) }
            query(document: PAGE, variables: variables)
          end

          def lookup(number:, issue:, **)
            repository, = query(document: REVISION, variables: { number: number, issue: issue })
            repository[issue ? :issue : :pullRequest]
          end

          def changed_paths(node:, **)
            count = node[:changedFiles]
            return unless count.is_a?(Integer) && count.between?(1, Legion::Extensions::Github::Helpers::TechnicalPolicy::MAX_CHANGED_PATHS)

            paginate_changed_files(node: node, count: count)
          end

          def evidence(number:, head:, merge:, **, &)
            variables = { number: number, depth: @policy.fetch(:history_commits) }
            pull, observed_at = revision(document: CHECKS, variables: variables, head: head, merge: merge)
            links = issue_links(references: pull.fetch(:closingIssuesReferences), observed_at: observed_at, &)
            return unless links

            origin = @origin.revision_origin(pull: pull, links: links)
            return unless origin

            history = Legion::Extensions::Github::Helpers::CheckHistory.new(policy: @policy)
            { closes: links.fetch(:issues).map { |issue| issue.fetch(:number) }, issue_links: links, origin_status: origin }
              .merge(history.evaluate(pull: pull, head: head))
          end

          def paginate_changed_files(node:, count:, **)
            paths = []
            cursor = nil
            head = node.fetch(:headRefOid)
            merge = node.dig(:mergeCommit, :oid)
            page = 0

            while page < @policy.fetch(:file_pages)
              files = page.zero? ? node[:files] : file_page_at(number: node.fetch(:number), cursor: cursor, head: head, merge: merge, count: count)
              return unless files

              next_cursor = validated_file_page(files: files, paths: paths, count: count)
              return @origin.canonical_paths(paths: paths) if next_cursor == :complete
              return if next_cursor.nil? || next_cursor == cursor

              cursor = next_cursor
              page += 1
            end
            nil
          end

          def file_page_at(number:, cursor:, head:, merge:, count:, **)
            pull, = revision(document: FILES, variables: { number: number, after: cursor }, head: head, merge: merge)
            pull[:files] if count.eql?(pull[:changedFiles])
          end

          def validated_file_page(files:, paths:, count:, **)
            return unless files.is_a?(Hash) && files[:pageInfo].is_a?(Hash)

            nodes = files[:nodes]
            return unless valid_file_nodes?(nodes: nodes, collected: paths.size, count: count)

            nodes.each { |file| paths << file[:path] }
            page_cursor(info: files[:pageInfo], collected: paths.size, count: count)
          end

          def valid_file_nodes?(nodes:, collected:, count:, **)
            nodes.is_a?(Array) && nodes.size.between?(1, 100) && nodes.all?(Hash) && collected + nodes.size <= count
          end

          def page_cursor(info:, collected:, count:, **)
            return :complete if info[:hasNextPage] == false && collected == count
            return unless info[:hasNextPage] == true && collected < count

            cursor = info[:endCursor]
            cursor if cursor.is_a?(String) && !cursor.empty?
          end

          def issue_links(references:, observed_at:, **, &)
            linked = references.fetch(:nodes).select { |issue| issue.dig(:repository, :nameWithOwner)&.casecmp?(@repository) }
            ids = linked.to_h { |issue| [issue.fetch(:id), issue.fetch(:number)] }
            truncated = references.dig(:pageInfo, :hasNextPage) != false
            return { truncated: truncated, observed_at: observed_at.utc.iso8601, issues: [] } if ids.empty?

            _, at, nodes = query(document: LINKS, variables: { ids: ids.keys })
            return unless complete_links?(nodes: nodes, ids: ids) && block_given? && nodes.all?(&)

            issues = nodes.map { |issue| issue_state(issue: issue) }.sort_by { |issue| issue.fetch(:number) }
            truncated ||= issues.any? { |issue| issue[:state] == 'CLOSED' && (!issue[:closed_at] || !issue[:closer]) }
            { truncated: truncated, observed_at: at.utc.iso8601, issues: issues }
          end

          def complete_links?(nodes:, ids:, **)
            return false unless nodes.is_a?(Array) && nodes.size == ids.size && nodes.all?(Hash)
            return false unless nodes.uniq { |issue| issue.fetch(:id) }.size == ids.size

            nodes.all? do |issue|
              issue.dig(:repository, :nameWithOwner)&.casecmp?(@repository) &&
                issue.dig(:repository, :visibility) == 'PUBLIC' && ids[issue.fetch(:id)] == issue.fetch(:number)
            end
          end

          def issue_state(issue:, **)
            timeline = issue.fetch(:timelineItems).fetch(:nodes)
            reopened = timeline.reverse.find { |item| item[:__typename] == 'ReopenedEvent' }
            closer = latest_closer(item: timeline.last) if issue[:state] == 'CLOSED'
            { number: issue.fetch(:number), created_at: issue.fetch(:createdAt), state: issue.fetch(:state),
              state_reason: issue[:stateReason], closed_at: issue[:closedAt], reopened_at: reopened&.fetch(:createdAt), closer: closer }
          end

          def latest_closer(item:, **)
            return unless item && item[:__typename] == 'ClosedEvent'

            entity = item[:closer]
            return unless entity&.dig(:repository, :nameWithOwner)&.casecmp?(@repository)

            sha = case entity[:__typename]
                  when 'PullRequest' then entity.dig(:mergeCommit, :oid)
                  when 'Commit' then entity[:oid]
                  end
            return unless sha

            { repository: @repository, number: entity[:number], sha: sha, at: item.fetch(:createdAt) }
          end

          def revision(document:, variables:, head:, merge:, **)
            repository, at = query(document: document, variables: variables)
            pull = repository.fetch(:pullRequest)
            unless pull.fetch(:headRefOid) == head && pull.dig(:mergeCommit, :oid) == merge
              raise Legion::Extensions::Github::Error, 'GitHub revision changed while collecting evidence'
            end

            [pull, at]
          end

          def query(document:, variables:, **)
            response = @connection.post('/graphql', json_dump({ query: document, variables: @variables.merge(variables) })) do |request|
              request.options.open_timeout = request.options.timeout = @policy.fetch(:timeout_seconds)
            end
            body = response.body
            unless response.success? && body.is_a?(Hash) && !body.key?(:errors)
              raise Legion::Extensions::Github::Error, "GitHub technical query failed (HTTP #{response.status})"
            end

            repository = body.dig(:data, :repository)
            unless repository && repository[:nameWithOwner]&.casecmp?(@repository) && repository[:visibility] == 'PUBLIC'
              raise Legion::Extensions::Github::Error, 'GitHub did not confirm the requested public repository'
            end

            [repository, Time.httpdate(response.headers.fetch('date')), body.dig(:data, :nodes)]
          end
        end
      end
    end
  end
end
