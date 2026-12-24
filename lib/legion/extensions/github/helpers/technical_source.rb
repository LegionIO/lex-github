# frozen_string_literal: true

require 'time'
require 'legion/extensions/github/client'
require 'legion/extensions/github/errors'

module Legion
  module Extensions
    module Github
      module Helpers
        class TechnicalSource
          # GitHub accepts up to 100 nodes per connection. Truncated evidence
          # must never stand in for a complete file, label or check list.
          PAGE = <<~GRAPHQL
            query Changes($owner:String!, $repo:String!, $size:Int!, $issues:String, $pulls:String) {
              repository(owner:$owner, name:$repo) {
                nameWithOwner visibility
                issues(first:$size, after:$issues, states:OPEN, orderBy:{field:UPDATED_AT,direction:DESC}) {
                  pageInfo { hasNextPage }
                  edges { cursor node {
                    number title body state updatedAt author { __typename login } authorAssociation
                    labels(first:100) { nodes { name } pageInfo { hasNextPage } }
                  } }
                }
                pulls:pullRequests(first:$size, after:$pulls, states:MERGED, orderBy:{field:UPDATED_AT,direction:DESC}) {
                  pageInfo { hasNextPage }
                  edges { cursor node {
                    number title body state updatedAt author { __typename login } authorAssociation
                    headRefName headRefOid mergedAt mergeCommit { oid }
                    labels(first:100) { nodes { name } pageInfo { hasNextPage } }
                    files(first:100) { nodes { path } pageInfo { hasNextPage endCursor } }
                  } }
                }
              }
            }
          GRAPHQL

          FILES = <<~GRAPHQL
            query Paths($owner:String!, $repo:String!, $number:Int!, $after:String!) {
              repository(owner:$owner, name:$repo) {
                nameWithOwner visibility
                pullRequest(number:$number) {
                  headRefOid mergeCommit { oid }
                  files(first:100, after:$after) { nodes { path } pageInfo { hasNextPage endCursor } }
                }
              }
            }
          GRAPHQL

          CHECKS = <<~GRAPHQL
            query Evidence($owner:String!, $repo:String!, $number:Int!) {
              repository(owner:$owner, name:$repo) {
                nameWithOwner visibility
                pullRequest(number:$number) {
                  headRefOid mergeCommit { oid }
                  closingIssuesReferences(first:100) { nodes { number repository { nameWithOwner } } pageInfo { hasNextPage } }
                  commits(last:1) { nodes { commit {
                    oid statusCheckRollup { contexts(first:100) {
                      pageInfo { hasNextPage } nodes {
                        __typename
                        ... on CheckRun {
                          isRequired(pullRequestNumber:$number) name status conclusion
                          checkSuite { commit { oid } workflowRun { event } }
                        }
                        ... on StatusContext { isRequired(pullRequestNumber:$number) }
                      }
                    } }
                  } } }
                }
              }
            }
          GRAPHQL

          def initialize(repository:, policy:, **)
            @repository = repository
            @policy = policy
            owner, repo = repository.split('/')
            @variables = { owner: owner, repo: repo }
            @connection = Legion::Extensions::Github::Client.new.connection(owner: owner, repo: repo)
          end

          def page(checkpoint:, **)
            variables = { size: @policy.fetch(:page_size), issues: checkpoint.dig(:issues, :after), pulls: checkpoint.dig(:pulls, :after) }
            query(document: PAGE, variables: variables)
          end

          def independent_files?(node:, **)
            files = node.fetch('files')
            @policy.fetch(:file_pages).times do |index|
              if index.positive?
                variables = { number: node.fetch('number'), after: files.fetch('pageInfo').fetch('endCursor') }
                pull = revision(document: FILES, variables: variables, head: node.fetch('headRefOid'), merge: node.dig('mergeCommit', 'oid'))
                files = pull.fetch('files')
              end
              return false if files.fetch('nodes').any? { |file| file.fetch('path').match?(Legion::Extensions::Github::SELF_WORK) }
              return true if files.dig('pageInfo', 'hasNextPage') == false
            end
            false
          end

          def evidence(number:, head:, merge:, **)
            pull = revision(document: CHECKS, variables: { number: number }, head: head, merge: merge)
            links = pull.fetch('closingIssuesReferences')
            closes = links.fetch('nodes').filter_map { |link| link.fetch('number') if link.dig('repository', 'nameWithOwner')&.casecmp?(@repository) }
            { closes: closes.uniq.sort, checks: checks(pull: pull, head: head) }.compact
          end

          private

          def revision(document:, variables:, head:, merge:, **)
            repository, = query(document: document, variables: variables)
            pull = repository.fetch('pullRequest')
            unless pull.fetch('headRefOid') == head && pull.dig('mergeCommit', 'oid') == merge
              raise Legion::Extensions::Github::Error, 'GitHub revision changed while collecting evidence'
            end

            pull
          end

          def query(document:, variables:, **)
            response = @connection.post('/graphql', { query: document, variables: @variables.merge(variables) }) do |request|
              request.options.open_timeout = request.options.timeout = @policy.fetch(:timeout_seconds)
            end
            body = response.body
            unless response.success? && body.is_a?(Hash) && !body.key?('errors')
              raise Legion::Extensions::Github::Error, "GitHub technical query failed (HTTP #{response.status})"
            end

            repository = body.dig('data', 'repository')
            unless repository && repository['nameWithOwner']&.casecmp?(@repository) && repository['visibility'] == 'PUBLIC'
              raise Legion::Extensions::Github::Error, 'GitHub did not confirm the requested public repository'
            end

            [repository, Time.httpdate(response.headers.fetch('date'))]
          end

          def checks(pull:, head:, **)
            commit = pull.dig('commits', 'nodes', 0, 'commit')
            return unless commit && commit['oid'] == head

            data = commit.dig('statusCheckRollup', 'contexts')
            return unless data && data.dig('pageInfo', 'hasNextPage') == false

            required = data.fetch('nodes').select { |check| check.fetch('isRequired') == true }
            return unless required.all? { |check| check['__typename'] == 'CheckRun' && check.dig('checkSuite', 'commit', 'oid') == head }
            return unless required.all? { |run| run.dig('checkSuite', 'workflowRun', 'event') }

            runs = required.select { |run| run.dig('checkSuite', 'workflowRun', 'event') == 'pull_request' }
            return if runs.empty? || runs.uniq { |run| run.fetch('name') }.size != runs.size

            check_totals(runs: runs)
          end

          def check_totals(runs:, **)
            return unless runs.all? { |run| run['status'] == 'COMPLETED' && run['conclusion'] }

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
        end
      end
    end
  end
end
