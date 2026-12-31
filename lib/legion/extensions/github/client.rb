# frozen_string_literal: true

require 'legion/json'
require 'legion/extensions/github/errors'
require 'legion/extensions/github/helpers/client'
require 'legion/extensions/github/helpers/cache'
require 'legion/extensions/github/helpers/technical_origin'
require 'legion/extensions/github/runners/repositories'
require 'legion/extensions/github/runners/issues'
require 'legion/extensions/github/runners/pull_requests'
require 'legion/extensions/github/runners/users'
require 'legion/extensions/github/runners/organizations'
require 'legion/extensions/github/runners/gists'
require 'legion/extensions/github/runners/search'
require 'legion/extensions/github/runners/commits'
require 'legion/extensions/github/runners/labels'
require 'legion/extensions/github/runners/comments'
require 'legion/extensions/github/runners/branches'
require 'legion/extensions/github/runners/contents'
require 'legion/extensions/github/runners/actions'
require 'legion/extensions/github/runners/checks'
require 'legion/extensions/github/runners/releases'
require 'legion/extensions/github/runners/deployments'
require 'legion/extensions/github/runners/repository_webhooks'
require 'legion/extensions/github/app/runners/auth'
require 'legion/extensions/github/app/runners/webhooks'
require 'legion/extensions/github/app/runners/manifest'
require 'legion/extensions/github/app/runners/installations'
require 'legion/extensions/github/app/runners/credential_store'
require 'legion/extensions/github/oauth/runners/auth'

module Legion
  module Extensions
    module Github
      class Client
        include Legion::JSON::Helper
        include Legion::Extensions::Github::Helpers::Client
        include Legion::Extensions::Github::Helpers::Cache
        include Legion::Extensions::Github::Runners::Repositories
        include Legion::Extensions::Github::Runners::Issues
        include Legion::Extensions::Github::Runners::PullRequests
        include Legion::Extensions::Github::Runners::Users
        include Legion::Extensions::Github::Runners::Organizations
        include Legion::Extensions::Github::Runners::Gists
        include Legion::Extensions::Github::Runners::Search
        include Legion::Extensions::Github::Runners::Commits
        include Legion::Extensions::Github::Runners::Labels
        include Legion::Extensions::Github::Runners::Comments
        include Legion::Extensions::Github::Runners::Branches
        include Legion::Extensions::Github::Runners::Contents
        include Legion::Extensions::Github::Runners::Actions
        include Legion::Extensions::Github::Runners::Checks
        include Legion::Extensions::Github::Runners::Releases
        include Legion::Extensions::Github::Runners::Deployments
        include Legion::Extensions::Github::Runners::RepositoryWebhooks
        include Legion::Extensions::Github::App::Runners::Auth
        include Legion::Extensions::Github::App::Runners::Webhooks
        include Legion::Extensions::Github::App::Runners::Manifest
        include Legion::Extensions::Github::App::Runners::Installations
        include Legion::Extensions::Github::App::Runners::CredentialStore
        include Legion::Extensions::Github::OAuth::Runners::Auth

        EVIDENCE_PAGE_LIMIT = 100
        EVIDENCE_IDENTITY = <<~GRAPHQL
          fragment EvidenceIdentity on PullRequest {
            id number headRefOid baseRefName baseRefOid state isDraft updatedAt reviewDecision
            baseRepository { id nameWithOwner }
            threadCount: reviewThreads { totalCount }
            reviewCount: latestReviews { totalCount }
            commits(last: 1) { nodes { commit {
              oid statusCheckRollup {
                commit { oid } state contextCount: contexts { totalCount }
                checkRunCountsByState { count state }
                statusContextCountsByState { count state }
              }
            } } }
          }
        GRAPHQL
        EVIDENCE_IDENTITY_QUERY = <<~GRAPHQL.freeze
          query PullRequestIdentity($owner: String!, $repo: String!, $number: Int!) {
            repository(owner: $owner, name: $repo) {
              nameWithOwner pullRequest(number: $number) { ...EvidenceIdentity }
            }
          }
          #{EVIDENCE_IDENTITY}
        GRAPHQL
        EVIDENCE_QUERY = <<~GRAPHQL.freeze
          query PullRequestEvidence($owner: String!, $repo: String!, $number: Int!, $pullId: ID!,
                                    $checks: String, $threads: String, $reviews: String) {
            repository(owner: $owner, name: $repo) {
              nameWithOwner pullRequest(number: $number) {
                ...EvidenceIdentity
                threads: reviewThreads(first: 100, after: $threads) {
                  totalCount pageInfo { hasNextPage endCursor }
                  nodes { id isResolved isOutdated }
                }
                reviews: latestReviews(first: 100, after: $reviews) {
                  totalCount pageInfo { hasNextPage endCursor }
                  nodes { id state commit { oid } }
                }
                commits(last: 1) { nodes { commit { statusCheckRollup {
                  contexts(first: 100, after: $checks) {
                    totalCount pageInfo { hasNextPage endCursor } nodes {
                      __typename
                      ... on CheckRun { id status conclusion isRequired(pullRequestId: $pullId) checkSuite { commit { oid } } }
                      ... on StatusContext { id state isRequired(pullRequestId: $pullId) commit { oid } }
                    }
                  }
                } } } }
              }
            }
          }
          #{EVIDENCE_IDENTITY}
        GRAPHQL

        class EvidenceUnavailable < Legion::Extensions::Github::Error
          attr_reader :reason

          def initialize(reason:, **)
            @reason = reason
            super("GitHub PR evidence unavailable (#{reason})")
          end
        end
        private_constant :EVIDENCE_PAGE_LIMIT, :EVIDENCE_IDENTITY, :EVIDENCE_IDENTITY_QUERY, :EVIDENCE_QUERY, :EvidenceUnavailable

        attr_reader :opts

        def initialize(token: nil, api_url: 'https://api.github.com', **extra)
          @opts = { token: token, api_url: api_url, **extra }
        end

        def connection(**override)
          super(**@opts.merge(override))
        end

        # Facts for a single immutable candidate, without an approval policy.
        def pull_request_evidence(owner:, repo:, pull_number:, expected_head_sha:, **)
          evidence_inputs!(owner: owner, repo: repo, number: pull_number, head: expected_head_sha)
          variables = { owner: owner, repo: repo, number: pull_number }
          scope = { repository: "#{owner}/#{repo}", number: pull_number, head: expected_head_sha }
          conn = connection(owner: owner, repo: repo, json_decoder: Legion::JSON)
          initial = evidence_request(conn: conn, query: EVIDENCE_IDENTITY_QUERY, variables: variables)
          identity = evidence_identity(body: initial, **scope)
          collections = evidence_pages(conn: conn, variables: variables.merge(pullId: identity[:id]), identity: identity, scope: scope)
          closing = evidence_request(conn: conn, query: EVIDENCE_IDENTITY_QUERY, variables: variables)
          raise EvidenceUnavailable.new(reason: :changed_evidence) unless identity == evidence_identity(body: closing, **scope)

          evidence_result(identity: identity, collections: collections)
        rescue EvidenceUnavailable => e
          handle_exception(e, level: :warn, operation: :read_pull_request_evidence)
          { success: false, complete: false, reason: e.reason }
        end

        # Local only. The registered task owns the repository and revision.
        def recheck_technical_origin(parent_id:, **)
          result = Legion::Extensions::Github::Helpers::TechnicalOrigin.new.recheck(parent_id: parent_id)
          result.merge(success: result[:origin_status] == 'screened', parent_id: parent_id)
        end

        def evidence_request(conn:, query:, variables:, **)
          # Reuse the configured endpoint and native credential chain, including Enterprise.
          path = conn.url_prefix.path.sub(%r{/api/v3/?\z}, '/api/graphql')
          path = "#{path.delete_suffix('/')}/graphql" unless path.end_with?('/api/graphql')
          response = conn.post(path, json_dump({ query: query, variables: variables })) do |request|
            request.options.open_timeout ||= 10
            request.options.timeout ||= 30
          end
          raise EvidenceUnavailable.new(reason: :http_error) unless response.success?

          body = response.body
          raise EvidenceUnavailable.new(reason: :graphql_error) unless body.is_a?(Hash) && !body.key?(:errors)

          body
        end

        def evidence_inputs!(owner:, repo:, number:, head:, **)
          unless [owner, repo].all? { |value| value.is_a?(String) && !value.strip.empty? } &&
                 number.is_a?(Integer) && number.positive? && head.is_a?(String) && head.match?(/\A[0-9a-f]{40}\z/)
            raise ArgumentError, 'PR evidence requires a repository, positive PR number and full commit SHA'
          end
        end

        def evidence_identity(body:, repository:, number:, head:, **)
          data = body[:data]
          source = data[:repository] if data.is_a?(Hash)
          unless source in { nameWithOwner: String => name, pullRequest: { id: String => id, number: ^number } => pull }
            raise EvidenceUnavailable.new(reason: :missing_identity)
          end
          raise EvidenceUnavailable.new(reason: :missing_identity) unless name.casecmp?(repository) && !id.empty?
          raise EvidenceUnavailable.new(reason: :head_mismatch) unless pull[:headRefOid] == head

          unless pull in { baseRepository: { id: String => target_id, nameWithOwner: String => target_name }, baseRefName: String => ref,
                           baseRefOid: String => base_sha, state: String, isDraft: true | false, updatedAt: String,
                           reviewDecision: String | nil, threadCount: { totalCount: Integer => threads },
                           reviewCount: { totalCount: Integer => reviews }, commits: { nodes: [{ commit: { oid: ^head, statusCheckRollup: rollup } }] } }
            raise EvidenceUnavailable.new(reason: :incomplete_identity)
          end
          unless target_name.casecmp?(repository) && !target_id.empty? && !ref.empty? && base_sha.match?(/\A[0-9a-f]{40}\z/) && threads >= 0 && reviews >= 0
            raise EvidenceUnavailable.new(reason: :incomplete_identity)
          end

          fields = %i[id number headRefOid baseRepository baseRefName baseRefOid state isDraft updatedAt reviewDecision threadCount reviewCount]
          pull.slice(*fields).merge(repository: name, rollup: evidence_rollup(rollup: rollup, head: head))
        end

        def evidence_rollup(rollup:, head:, **)
          return if rollup.nil?

          unless rollup in { commit: { oid: ^head }, state: String, contextCount: { totalCount: Integer => count } }
            raise EvidenceUnavailable.new(reason: :incomplete_checks)
          end
          raise EvidenceUnavailable.new(reason: :incomplete_checks) if count.negative?

          rollup.slice(:commit, :state, :contextCount, :checkRunCountsByState, :statusContextCountsByState)
        end

        def evidence_pages(conn:, variables:, identity:, scope:, **)
          totals = { checks: identity.dig(:rollup, :contextCount, :totalCount), threads: identity[:threadCount][:totalCount],
                     reviews: identity[:reviewCount][:totalCount] }
          collections = totals.to_h { |key, total| [key, { total: total, nodes: [], cursors: [], complete: false }] }
          EVIDENCE_PAGE_LIMIT.times do
            page = evidence_request(conn: conn, query: EVIDENCE_QUERY, variables: variables)
            raise EvidenceUnavailable.new(reason: :changed_evidence) unless identity == evidence_identity(body: page, **scope)

            pull = page[:data][:repository][:pullRequest]
            rollup = pull[:commits][:nodes].first[:commit][:statusCheckRollup]
            { checks: rollup && rollup[:contexts], threads: pull[:threads], reviews: pull[:reviews] }.each do |key, data|
              next if collections[key][:complete]

              evidence_page!(collection: collections[key], page: data, absent: key == :checks && rollup.nil?)
              variables[key] = collections[key][:cursors].last
            end
            return collections if collections.values.all? { |collection| collection[:complete] }
          end
          raise EvidenceUnavailable.new(reason: :pagination_limit)
        end

        def evidence_page!(collection:, page:, absent:, **)
          if absent
            collection[:complete] = true
            return
          end
          unless page in { totalCount: Integer => total, nodes: Array => nodes, pageInfo: { hasNextPage: true | false => more, endCursor: cursor } }
            raise EvidenceUnavailable.new(reason: :incomplete_page)
          end
          raise EvidenceUnavailable.new(reason: :changed_evidence) unless total == collection[:total]
          raise EvidenceUnavailable.new(reason: :incomplete_page) unless nodes.size <= 100 && nodes.all? { |node| node in { id: String } }

          collection[:nodes].concat(nodes)
          ids = collection[:nodes].map { |node| node[:id] }
          raise EvidenceUnavailable.new(reason: :incomplete_page) unless ids.none?(&:empty?) && ids.uniq.size == ids.size && ids.size <= total

          if more
            evidence_cursor!(collection: collection, cursor: cursor, nodes: nodes)
          else
            raise EvidenceUnavailable.new(reason: :incomplete_page) unless ids.size == total

            collection[:complete] = true
          end
        end

        def evidence_cursor!(collection:, cursor:, nodes:, **)
          unless nodes.any? && cursor.is_a?(String) && !cursor.empty? && !collection[:cursors].include?(cursor)
            raise EvidenceUnavailable.new(reason: :incomplete_page)
          end

          collection[:cursors] << cursor
        end

        def evidence_check(node:, head:, **)
          case node
          in { __typename: 'CheckRun', id: String, isRequired: true | false, status: String, conclusion: String | nil, checkSuite: { commit: { oid: ^head } } }
            fields = node.slice(:id, :status, :conclusion)
          in { __typename: 'StatusContext', id: String, isRequired: true | false, state: String, commit: { oid: ^head } }
            fields = node.slice(:id, :state)
          else
            raise EvidenceUnavailable.new(reason: :incomplete_checks)
          end
          fields.merge(type: node[:__typename], required: node[:isRequired], commit_sha: head)
        end

        def evidence_thread(node:, **)
          unless node in { id: String, isResolved: true | false, isOutdated: true | false }
            raise EvidenceUnavailable.new(reason: :incomplete_threads)
          end

          { id: node[:id], resolved: node[:isResolved], outdated: node[:isOutdated] }
        end

        def evidence_review(node:, **)
          unless node in { id: String, state: String, commit: { oid: String } | nil }
            raise EvidenceUnavailable.new(reason: :incomplete_reviews)
          end

          { id: node[:id], state: node[:state], commit_sha: node.dig(:commit, :oid) }
        end

        def evidence_result(identity:, collections:, **)
          contexts = collections[:checks][:nodes].map { |node| evidence_check(node: node, head: identity[:headRefOid]) }
          threads = collections[:threads][:nodes].map { |node| evidence_thread(node: node) }
          reviews = collections[:reviews][:nodes].map { |node| evidence_review(node: node) }
          target = identity[:baseRepository]
          { success: true, complete: true, repository: identity[:repository], pull_number: identity[:number], head_sha: identity[:headRefOid],
            target: { repository: target[:nameWithOwner], ref: identity[:baseRefName], sha: identity[:baseRefOid] },
            state: identity[:state], draft: identity[:isDraft], review_decision: identity[:reviewDecision],
            checks: identity[:rollup] && { commit_sha: identity[:headRefOid], state: identity[:rollup][:state], contexts: contexts },
            latest_reviews: reviews, review_threads: threads }
        end
      end
    end
  end
end
