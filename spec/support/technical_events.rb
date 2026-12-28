# frozen_string_literal: true

require 'sequel'
require 'sequel/extensions/migration'

# Standalone specs record the host's runner declarations without loading the
# daemon or making it a dependency of the GitHub client.
module Legion
  module Extensions
    module Definitions
      def definition(name, **fields)
        (@definitions ||= {})[name] = fields
      end

      def definition_for(name)
        @definitions.fetch(name)
      end
    end
  end
end

require 'legion/extensions/github/runners/technical_events'

module TechnicalEventsFixture
  def self.setup
    database = Sequel.sqlite
    Sequel::Model.db = database
    migrations = File.join(Gem.loaded_specs.fetch('legion-data').full_gem_path, 'lib/legion/data/migrations')
    %w[004_add_extensions 005_add_runners 006_add_functions 008_add_tasks 024_add_tenant_partition_columns 032_add_task_cancelled_at].each do |name|
      load File.join(migrations, "#{name}.rb")
      Sequel::Migration.descendants.pop.apply(database, :up)
    end
    # Exercise the optional execution scope in the host's guarded status writer.
    database.alter_table(:tasks) do
      add_column :execution_token, String
      add_column :attempt_id, Integer
    end
    Sequel::Migrator.run(database, File.expand_path('../../lib/legion/extensions/github/data/migrations', __dir__))

    require 'legion/data/models/extension'
    require 'legion/data/models/runner'
    require 'legion/data/models/function'
    require 'legion/data/models/task'
    require 'legion/extensions/github/data/models/github_technical_feed'
    database
  end

  def new_task(tenant: nil, repo: repository, **)
    Legion::Data::Model::Task.create(function_id: function.id, function_args: Legion::JSON.dump({ repository: repo }),
                                     status: 'task.queued', tenant_id: tenant)
  end

  def scheduled_task(slot:, schedule: 1, overlap_policy: nil, **)
    payload = { schedule_id: schedule, occurrence_id: slot, overlap_policy: overlap_policy }.compact
    new_task(**).update(payload: Legion::JSON.dump(payload))
  end

  def issue(number: 1, **changes)
    { number: number, title: 'Queue fairness', body: 'Detailed report', state: 'OPEN', updatedAt: '2026-01-01T01:00:00Z',
      createdAt: '2025-12-30T09:00:00Z', stateReason: nil, timelineItems: { nodes: [] },
      author: { __typename: 'User', login: 'contributor' }, authorAssociation: 'MEMBER',
      labels: { nodes: [], pageInfo: { hasNextPage: false } } }.merge(changes)
  end

  def pull(number: 2, **changes)
    issue(number: number, state: 'MERGED', mergedAt: '2026-01-01T00:00:00Z', mergeCommit: { oid: merge_sha },
          headRefName: 'fix/queue', headRefOid: head_sha, changedFiles: 1,
          files: { nodes: [{ path: 'lib/queue.rb' }], pageInfo: { hasNextPage: false } }).merge(changes)
  end

  def stream(nodes:, more: false, **)
    { edges: nodes.map { |node| { cursor: "cursor-#{node[:number]}", node: node } }, pageInfo: { hasNextPage: more } }
  end

  def page(issues: [], pulls: [], more: false, **attributes)
    { issues: stream(nodes: issues, more: more), pulls: stream(nodes: pulls) }.merge(attributes)
  end

  def check(name: 'RSpec', conclusion: 'SUCCESS', event: 'pull_request', oid: head_sha, workflow: 'workflow-1', **changes)
    { __typename: 'CheckRun', name: name, status: 'COMPLETED', conclusion: conclusion, isRequired: true,
      completedAt: '2025-12-31T23:00:00Z', checkSuite: { commit: { oid: oid }, workflowRun: { event: event, workflow: { id: workflow } } } }.merge(changes)
  end

  def revision(oid:, checks:, more: false, message: 'Fix queue ordering', **)
    { commit: { oid: oid, message: message, statusCheckRollup: { contexts: { nodes: checks, pageInfo: { hasNextPage: more } } } } }
  end

  def evidence(checks: [check], more: false, history: [], linked: false, **)
    links = [{ id: 'other', number: 77, repository: { nameWithOwner: 'other/repo' } }]
    links << { id: 'issue', number: 1, repository: { nameWithOwner: repository } } if linked
    commits = [*history, revision(oid: head_sha, checks: checks, more: more)]
    { pullRequest: { headRefOid: head_sha, mergeCommit: { oid: merge_sha }, mergedAt: '2026-01-01T00:00:00Z',
                     closingIssuesReferences: { nodes: links, pageInfo: { hasNextPage: false } },
                     commits: { nodes: commits, totalCount: commits.size, pageInfo: { hasPreviousPage: false } } } }
  end

  def linked_issue(**changes)
    owner = { nameWithOwner: repository, visibility: 'PUBLIC' }
    closer = { __typename: 'PullRequest', number: 2, mergeCommit: { oid: merge_sha }, repository: owner }
    close = { __typename: 'ClosedEvent', closer: closer, createdAt: '2026-01-01T00:00:02Z' }
    issue(id: 'issue', repository: owner, state: 'CLOSED', stateReason: 'COMPLETED', closedAt: '2026-01-01T00:00:01Z',
          timelineItems: { nodes: [close] }).merge(changes)
  end
end
