# frozen_string_literal: true

require 'support/technical_events'

RSpec.describe Legion::Extensions::Github::Runners::TechnicalEvents do
  include TechnicalEventsFixture

  let(:repository) { 'LegionIO/legion-data' }
  let(:policy) { Legion::Extensions::Github.default_settings.fetch(:technical_events).merge(enabled: true) }
  let(:runner) { Object.new.extend(described_class) }
  let(:extension) { Legion::Data::Model::Extension.where(namespace: Legion::Extensions::Github.name).first }
  let(:registered) { Legion::Data::Model::Runner.create(extension_id: extension.id, name: 'technical_events', namespace: described_class.name) }
  let(:function) { Legion::Data::Model::Function.create(runner_id: registered.id, name: 'collect') }
  let(:task) { new_task }
  let(:feed) { Legion::Extensions::Github::Data::Model::GithubTechnicalFeed }
  let(:head_sha) { 'a' * 40 }
  let(:merge_sha) { 'b' * 40 }
  let(:date) { Time.utc(2026, 1, 2) }
  let(:responses) { [] }
  let(:requests) { [] }
  let(:client) { Legion::Extensions::Github::Client.new }

  around { |example| TechnicalEventsFixture.with_data { example.run } }

  before do
    allow(runner).to receive_messages(settings: { technical_events:   policy,
                                                  collector_recovery: Legion::Extensions::Github.default_settings[:collector_recovery] }, data_connected?: true)
    allow(Legion::Extensions::Github::Client).to receive(:new).and_return(client)
    stubs = Faraday::Adapter::Test::Stubs.new
    stubs.post('/graphql') do |request|
      requests << Legion::JSON.load(request.body)
      response = responses.shift
      raise 'unexpected request' unless response

      response = response.call if response.is_a?(Proc)
      body = { data: { repository: { nameWithOwner: repository, visibility: 'PUBLIC' }.merge(response.except(:nodes)), nodes: response[:nodes] } }
      [200, { 'Content-Type' => 'application/json', 'Date' => date.httpdate }, Legion::JSON.dump(body)]
    end
    connection = Faraday.new(url: 'https://api.github.com') do |http|
      http.request :json
      http.response :json, parser_options: { decoder: Legion::JSON }
      http.adapter :test, stubs
    end
    tracked = satisfy { |name| policy[:repositories].include?("LegionIO/#{name}") }
    allow(client).to receive(:connection).with(owner: 'LegionIO', repo: tracked, json_decoder: Legion::JSON).and_return(connection)
  end

  def collect(source: task, **extra)
    runner.collect(repository: repository, task_id: source.id, **extra)
  end

  it 'declares the scheduled function and persistent output without exposing a tool' do
    expect(described_class.public_instance_methods(false)).to match_array(%i[collect recover_collectors])
    expect(described_class.methods(false) & Legion::Extensions::Github::Helpers::TechnicalPoll.public_instance_methods(false)).to be_empty
    definition = described_class.definition_for(:collect)
    expect(definition).to include(remote_invocable: true, mcp_exposed: false, conditional_skip: :queued)
    expect(definition.fetch(:outputs).select { |_, fields| fields[:persist] }.keys).to match_array(%i[success repository events])
    expect(described_class.definition_for(:recover_collectors)).to include(remote_invocable: true, mcp_exposed: false)
  end

  it 'recognizes a saved reply only for the original tenant, repository and task' do
    row = feed.create(tenant_id: '', repository: repository, pending_task_id: task.id,
                      pending: Legion::JSON.dump({ event: { event_id: 'retained-event', revision: head_sha }, checkpoint: {} }))
    before = row.values.dup
    expect(runner.collector_saved_reply_for?(task: task.values)).to be(true)
    expect(runner.collector_saved_reply_for?(task: task.values.merge(tenant_id: 'other'))).to be(false)
    expect(runner.collector_saved_reply_for?(task: task.values.merge(id: task.id + 1))).to be(false)
    expect(runner.collector_saved_reply_for?(task: task.values.merge(function_args: Legion::JSON.dump({ repository: 'LegionIO/LegionIO' })))).to be(false)
    expect { runner.recover_collectors(limit: 0) }.to raise_error(ArgumentError)
    expect(row.refresh.values).to eq(before)
    expect(requests).to be_empty
  end

  it 'reads the original receipt from its extension-owned table without fetching or replacing the row' do
    event = { event_id: 'retained-event' }
    checkpoint = { issues: { after: 'retained-cursor' } }
    saved = feed.create(tenant_id: '', repository: repository, generation: 7, checkpoint: Legion::JSON.dump(checkpoint),
                        pending_task_id: task.id, pending: Legion::JSON.dump({ event: event, checkpoint: checkpoint }))
    original = saved.values.dup
    Legion::Data::Models.bind_model(model: feed)

    expect(feed.table_name).to eq(:github_technical_feeds)
    expect(collect).to eq(success: true, repository: repository, events: [event])
    expect(feed[saved.id].values).to eq(original)
    expect(requests).to be_empty
  end

  it 'uses a disabled feed with exactly the five initial repositories' do
    defaults = Legion::Extensions::Github.default_settings.fetch(:technical_events)
    expect(defaults[:enabled]).to be(false)
    expect(defaults[:overlap_policy]).to eq('allow_one_stale')
    expect(Legion::Extensions::Github.technical_repositories(policy: defaults)).to eq(
      %w[LegionIO/LegionIO LegionIO/legion-data LegionIO/legion-transport LegionIO/legion-settings LegionIO/legion-llm]
    )
    policy[:enabled] = false
    expect(collect).to include(status: 'task.skipped', reason: :disabled)
    expect(requests).to be_empty
  end

  it 'rejects arbitrary repositories and training loops even in operator input' do
    %w[LegionIO/* other/legion-data LegionIO/../project LegionIO/lex-agentic-memory LegionIO/legion-gaia LegionIO/lex-synapse
       LegionIO/lex-mind-growth LegionIO/lex-coldstart].each do |name|
      expect { Legion::Extensions::Github.technical_repositories(policy: policy.merge(repositories: [name])) }.to raise_error(ArgumentError)
    end
    expect(runner.collect(repository: 'LegionIO/lex-untracked', task_id: task.id)).to include(reason: :untracked_repository)
    expect(collect(source: new_task(repo: 'LegionIO/LegionIO'))).to include(reason: :untracked_task)
    expect(collect(source: new_task.update(status: 'task.completed'))).to include(reason: :untracked_task)
    expect(collect(source: new_task.update(parent_id: task.id))).to include(reason: :untracked_task)
    expect(runner.collect(repository: repository)).to include(status: 'task.skipped')
    expect(requests).to be_empty
  end

  it 'filters self-work, generated and incomplete evidence before choosing one exact revision' do
    policy[:excluded_changes] = ["#{repository}#6"]
    policy[:excluded_authors] = ['ignored']
    excluded = [
      issue(number: 2, author: { __typename: 'Bot', login: 'robot' }), issue(number: 3, body: 'Derived from GAIA'),
      issue(number: 4, author: { __typename: 'User', login: 'ignored' }), issue(number: 5, title: 'Trial work'), issue(number: 6),
      issue(number: 7, labels: { nodes: [{ name: 'fleet:received' }], pageInfo: { hasNextPage: false } })
    ]
    responses << page(issues: [*excluded, issue])
    result = collect(api_url: 'https://invalid.example', token: 'not-forwarded', page: 500)
    reference = "github:#{repository}:issue:1"
    expect(result[:events]).to match([{ source: 'github', kind: 'open_issue', state: 'OPEN', repository: repository, number: 1, title: 'Queue fairness',
                                     origin_status: 'screened', origin_policy: a_string_matching(/\A[0-9a-f]{64}\z/),
                                     created_at: '2025-12-30T09:00:00Z', state_reason: nil, reopened_at: nil,
                                     author: 'contributor', author_association: 'MEMBER', source_id: reference,
                                     event_id: "#{reference}:2026-01-01T01:00:00Z", url: "https://github.com/#{repository}/issues/1",
                                     revision: '2026-01-01T01:00:00Z', occurred_at: '2026-01-01T01:00:00Z' }])
    expect(requests.first.fetch(:query)).to start_with('query Changes')
    expect(requests.first.fetch(:variables)).to eq(owner: 'LegionIO', repo: 'legion-data', size: policy[:page_size], issues: nil, pulls: nil)
    expect(feed.first.pending).not_to include('Detailed report')
  end

  it 'binds required checks to the PR head, omits scheduled and optional runs and trusts only same-repository closing links' do
    excluded = [pull(number: 7, headRefName: 'codex/revision'), pull(number: 8, files: { nodes: [{ path: 'lib/gaia.rb' }], pageInfo: { hasNextPage: false } }),
                pull(number: 9, files: nil)]
    responses << page(pulls: [*excluded, pull]) << evidence(linked: true, checks: [check, check(name: 'lint', conclusion: 'FAILURE'),
                                                                                   check(event: 'schedule', conclusion: 'FAILURE'), check(isRequired: false)])
    responses << { nodes: [linked_issue] }
    change = collect.fetch(:events).fetch(0)
    expect(change).to include(kind: 'merged_pull_request', state: 'MERGED', revision: merge_sha, event_id: "github:#{repository}:pull:2:#{merge_sha}",
                              head_sha: head_sha, closes: [1], checks: { passed: 1, failed: 1, pending: 0, skipped: 0 })
    expect(requests[1][:variables]).to include(number: 2, depth: policy[:history_commits])
    expect(requests[1][:query]).to start_with('query Evidence')
    expect(requests.last[:variables][:ids]).to eq(['issue'])
    expect(change[:issue_links]).to include(truncated: false, observed_at: date.iso8601)
    expect(change[:issue_links][:issues].first).to eq(number: 1, state: 'CLOSED', state_reason: 'COMPLETED', created_at: '2025-12-30T09:00:00Z',
                                                      closed_at: '2026-01-01T00:00:01Z', reopened_at: nil,
                                                      closer: { repository: repository, number: 2, sha: merge_sha, at: '2026-01-01T00:00:02Z' })
  end

  it 'checks every changed path at the same head before accepting a large merge' do
    first = pull(changedFiles: 2, files: { nodes: [{ path: 'lib/normal.rb' }], pageInfo: { hasNextPage: true, endCursor: 'file-100' } })
    second = pull(changedFiles: 2, files: { nodes: [{ path: 'lib/final.rb' }], pageInfo: { hasNextPage: false } })
    responses << page(pulls: [first]) << { pullRequest: second } << evidence
    expect(collect[:events].first[:revision]).to eq(merge_sha)
    expect(requests[1][:query]).to start_with('query Paths')
    expect(requests[1][:variables][:after]).to eq('file-100')
  end

  it 'retains bounded canonical changed paths only for a fully screened merged pull request' do
    responses << page(pulls: [pull]) << evidence
    change = collect.fetch(:events).fetch(0)
    expect(change).to include(origin_status: 'screened', changed_paths: ['lib/queue.rb'])

    multi = pull(number: 3, changedFiles: 2,
                 files: { nodes: [{ path: 'spec/test_spec.rb' }], pageInfo: { hasNextPage: true, endCursor: 'page-1' } })
    tail = pull(number: 3, changedFiles: 2,
                files: { nodes: [{ path: 'lib/main.rb' }], pageInfo: { hasNextPage: false } })
    responses << page(pulls: [multi]) << { pullRequest: tail } << evidence
    result = collect(source: new_task(tenant: 'sorted'))
    expect(result[:events].first[:changed_paths]).to eq(%w[lib/main.rb spec/test_spec.rb])

    truncated = evidence
    truncated[:pullRequest][:commits][:totalCount] = 15
    responses << page(pulls: [pull]) << truncated
    unverified = collect(source: new_task(tenant: 'unverified'))[:events].first
    expect(unverified).to include(origin_status: 'unverified')
    expect(unverified).not_to have_key(:changed_paths)
  end

  it 'fails closed on unsafe, duplicate, truncated or absent changed paths without exposing a partial list' do
    unsafe = [
      pull(number: 3, files: { nodes: [{ path: '.env' }], pageInfo: { hasNextPage: false } }),
      pull(number: 4, files: { nodes: [{ path: 'config/secrets.yml' }], pageInfo: { hasNextPage: false } }),
      pull(number: 5, files: { nodes: [{ path: 'keys/.ssh/id_rsa' }], pageInfo: { hasNextPage: false } }),
      pull(number: 6, files: { nodes: [{ path: 'lib/gaia_check.rb' }], pageInfo: { hasNextPage: false } }),
      pull(number: 7, changedFiles: 2, files: { nodes: [{ path: 'lib/ok.rb' }], pageInfo: { hasNextPage: false } }),
      pull(number: 8, changedFiles: 0, files: { nodes: [], pageInfo: { hasNextPage: false } }),
      pull(number: 9, changedFiles: 2, files: { nodes: [{ path: 'lib/a.rb' }, { path: 'lib/a.rb' }], pageInfo: { hasNextPage: false } })
    ]
    unsafe.each do |item|
      responses << page(pulls: [item])
      expect(collect(source: new_task(tenant: "unsafe-#{item[:number]}"))[:events]).to be_empty
    end
    expect(requests.size).to eq(unsafe.size)
  end

  it 'does not fetch details for foreign links or score a merge that closes a self-generated issue' do
    responses << page(pulls: [pull]) << evidence
    first = collect.fetch(:events).first
    expect(first[:issue_links]).to eq(truncated: false, observed_at: date.iso8601, issues: [])
    expect(requests.size).to eq(2)
    responses << page(pulls: [pull]) << evidence(linked: true) << { nodes: [linked_issue(body: 'generated by GAIA')] }
    expect(collect(source: new_task(tenant: 'other'))).to include(status: 'task.skipped', events: [])
    expect(requests.last[:variables][:ids]).to eq(['issue'])
  end

  it 'keeps an authoritative reopening distinct from the previous closure and records link truncation' do
    reopened = { __typename: 'ReopenedEvent', createdAt: '2026-01-01T07:00:00Z' }
    node = linked_issue(state: 'OPEN', stateReason: 'REOPENED', closedAt: nil)
    node[:timelineItems][:nodes] << reopened
    proof = evidence(linked: true)
    proof[:pullRequest][:closingIssuesReferences][:pageInfo][:hasNextPage] = true
    responses << page(pulls: [pull]) << proof << { nodes: [node] }
    links = collect[:events].first[:issue_links]
    expect(links[:truncated]).to be(true)
    expect(links[:issues].first).to include(state: 'OPEN', state_reason: 'REOPENED', closed_at: nil, closer: nil, reopened_at: reopened[:createdAt])
    responses << page(issues: [node])
    observation = collect(source: new_task(tenant: 'other'))[:events].first
    expect(observation).to include(state_reason: 'REOPENED', reopened_at: reopened[:createdAt])
  end

  it 'never invents a closer for an unconfirmed or inaccessible issue' do
    closed = linked_issue
    closed[:timelineItems][:nodes].first[:closer] = nil
    responses << page(pulls: [pull]) << evidence(linked: true) << { nodes: [closed] }
    details = collect[:events].first[:issue_links]
    expect(details).to include(truncated: true)
    expect(details[:issues].first[:closer]).to be_nil
    responses << page(pulls: [pull]) << evidence(linked: true) << { nodes: [nil] }
    expect(collect(source: new_task(tenant: 'other'))).to include(status: 'task.skipped')
  end

  it 'retains a direct closing commit and the exact issue state reason' do
    linked = linked_issue
    linked[:timelineItems][:nodes].first[:closer] = { __typename: 'Commit', oid: merge_sha, repository: { nameWithOwner: repository } }
    responses << page(pulls: [pull]) << evidence(linked: true) << { nodes: [linked] }
    closure = collect[:events].first[:issue_links][:issues].first
    expect(closure[:state_reason]).to eq('COMPLETED')
    expect(closure[:closer]).to eq(number: nil, sha: merge_sha, repository: repository, at: '2026-01-01T00:00:02Z')
  end

  it 'rejects a self-reference on a later page or an unverified tail without exceeding the request budget' do
    first = pull(changedFiles: 2, files: { nodes: [{ path: 'lib/normal.rb' }], pageInfo: { hasNextPage: true, endCursor: 'file-100' } })
    second = pull(changedFiles: 2, files: { nodes: [{ path: 'lib/agentic/late.rb' }], pageInfo: { hasNextPage: false } })
    responses << page(pulls: [first, pull(number: 3)]) << { pullRequest: second }
    expect(collect).to include(status: 'task.skipped')
    policy[:file_pages] = 1
    responses << page(pulls: [first.merge(number: 3)])
    expect(collect(source: new_task)).to include(status: 'task.skipped')
    expect(requests.last[:variables][:pulls]).to eq('cursor-2')
    expect(requests.size).to eq(3)
  end

  it 'skips a recent merge before the check window closes, then makes its settled result available' do
    item = pull(mergedAt: (date - 60).iso8601, updatedAt: (date - 60).iso8601)
    responses << page(pulls: [item])
    expect(collect).to include(status: 'task.skipped', events: [])
    allow(date).to receive(:httpdate).and_return((date + policy[:check_delay_seconds]).httpdate)
    responses << page(pulls: [item]) << evidence
    expect(collect(source: new_task)[:events].first.dig(:checks, :passed)).to eq(1)
  end

  it 'does not score incomplete, duplicate, skipped, unknown or unrelated checks' do
    variants = [evidence(checks: [check(status: 'IN_PROGRESS')]), evidence(checks: [check, check]),
                evidence(checks: [check(conclusion: 'SKIPPED')]), evidence(checks: [check(oid: merge_sha)]), evidence(more: true), evidence(checks: [])]
    variants.each_with_index do |variant, index|
      responses << page(pulls: [pull]) << variant
      expect(collect(source: new_task(tenant: "tenant-#{index}"))[:events].first).not_to have_key(:checks)
    end
  end

  it 'applies declared exclusions without case dependence on direct and linked changes' do
    policy[:excluded_changes] = ["#{repository.downcase}#1", "#{repository.upcase}#3"]
    responses << page(issues: [issue], pulls: [pull(number: 3), pull]) << evidence(linked: true) << { nodes: [linked_issue] }
    expect(collect).to include(status: 'task.skipped')
    expect(requests[1][:variables][:number]).to eq(2)
  end

  it 'excludes explicit generator declarations and mixed work across tracked repositories' do
    excluded = [issue(body: 'Generated by LegionIO'), issue(number: 3, body: "Details\nGenerated with Claude Code"),
                issue(number: 7, body: 'This pull request was generated by Copilot'),
                issue(number: 4, body: 'Generated by [Claude Code](https://example.test)'),
                issue(number: 5, title: 'Queue and GAIA settings'), issue(number: 6, body: '## Fleet Pipeline -- Draft PR')]
    policy[:repositories].each do |name|
      responses << page(issues: excluded, nameWithOwner: name)
      expect(runner.collect(repository: name, task_id: new_task(repo: name).id)).to include(status: 'task.skipped', events: [])
    end
  end

  it 'keeps ordinary vocabulary and incidental links while checking the linked issues independently' do
    body = "RuboCop autofix for a user trial expiration.\nSee LegionIO/legion-gaia#22 and https://github.com/LegionIO/lex-agentic-memory/pull/7."
    responses << page(pulls: [pull(title: 'Route canary deployment traffic', body: body)]) << evidence(linked: true) << { nodes: [linked_issue] }
    expect(collect[:events].first).to include(origin_status: 'screened')
    responses << page(pulls: [pull]) << evidence(linked: true) << { nodes: [linked_issue(body: 'Generated by LegionIO')] }
    expect(collect(source: new_task(tenant: 'other'))).to include(status: 'task.skipped')
  end

  it 'uses the exact commit window for mixed work without persisting the messages' do
    prior = revision(oid: 'c' * 40, checks: [], message: "Fix queue ordering\nEnable GAIA advisory")
    responses << page(pulls: [pull]) << evidence(history: [prior])
    expect(collect).to include(status: 'task.skipped')
    expect(requests.size).to eq(2)
    expect(requests.last[:query]).to include('oid message statusCheckRollup')
    responses << page(pulls: [pull]) << evidence
    result = collect(source: new_task(tenant: 'other'))
    expect(result[:events].first).to include(origin_status: 'screened')
    expect(Legion::JSON.dump(result)).not_to include('Fix queue ordering')
  end

  it 'keeps a factual head distinct from incomplete origin or evidence of assistance' do
    truncated = evidence
    truncated[:pullRequest][:commits][:totalCount] = 15
    absent = evidence
    absent[:pullRequest][:commits][:nodes].first[:commit].delete(:message)
    assisted = evidence
    assisted[:pullRequest][:commits][:nodes].first[:commit][:message] = "Fix ordering\nCo-authored-by: Copilot <example@example.test>"
    [truncated, absent, assisted].each_with_index do |details, i|
      responses << page(pulls: [pull]) << details
      record = collect(source: new_task(tenant: "sample-#{i}"))[:events].first
      expect(record).to include(origin_status: 'unverified', checks: include(passed: 1))
      expect(Legion::JSON.dump(record)).not_to include('example@example.test')
    end
  end

  context 'when a local client rechecks one completed collector task' do
    let(:reader) { Legion::Extensions::Github::Helpers::TechnicalOrigin }
    let(:cache) { {} }

    around do |example|
      Legion::Settings.with_overlay(extensions: { github: { technical_events: policy } }, data: { connected: true, tenant_id: nil }) do
        example.run
      end
    end

    before do
      allow(Legion::Cache::Local).to receive(:connected?).and_return(true)
      allow(Legion::Cache::Local).to receive(:get) { |key| cache[key] }
      allow(Legion::Cache::Local).to receive(:set) do |key, value, ttl:, async:|
        expect(async).to be(false)
        expect(ttl).to eq(2 * policy[:origin_ttl_seconds])
        cache[key] = value
      end
    end

    def complete_legacy(kind: :issue, **)
      if kind == :issue
        responses << page(issues: [issue])
      else
        responses << page(pulls: [pull]) << evidence
      end
      payload = collect
      event = payload[:events].first
      event.delete(:origin_status)
      event.delete(:origin_policy)
      task.update(status: 'task.completed', results: Legion::JSON.dump(payload))
      requests.clear
      event
    end

    def read_origin(event)
      reader.read(event: event, tenant_id: nil, parent_id: task.id)
    end

    it 'rechecks the same issue revision once and leaves the task and cursor untouched' do
      event = complete_legacy
      saved = task.values.dup
      prior = feed.first.values.dup
      expect(read_origin(event)).to include(origin_status: 'unverified', origin_reason: 'missing')
      expect(requests).to be_empty
      responses << { issue: issue }
      2.times do
        expect(client.recheck_technical_origin(parent_id: task.id, repository: 'other/project', number: 33)).to include(
          success: true, origin_status: 'screened', parent_id: task.id
        )
      end
      expect(read_origin(event)).to include(origin_status: 'screened', origin_reason: 'rechecked')
      expect(requests.size).to eq(1)
      expect(requests.first[:variables]).to eq(owner: 'LegionIO', repo: 'legion-data', issue: true, number: 1)
      expect(task.refresh.values).to eq(saved)
      expect(feed.first.values).to eq(prior)
      expect(cache.values.first.to_s).not_to include('Queue fairness', 'contributor')
    end

    it 'withholds changed, out-of-scope, expired or incorrectly typed evidence without contacting GitHub' do
      event = complete_legacy
      responses << { issue: issue }
      expect(client.recheck_technical_origin(parent_id: task.id)[:success]).to be(true)
      expect(read_origin(event.merge(title: 'different'))).to include(origin_reason: 'changed_receipt')
      expect(read_origin(event.merge(origin_policy: 'a' * 64))).to include(origin_reason: 'invalid_event')
      expect(reader.read(event: event, parent_id: task.id, tenant_id: 'other')).to include(origin_reason: 'invalid_scope')
      [nil, true, 'SCREENED', 'unverified'].each do |flag|
        expect(read_origin(event.merge(origin_status: flag))).to include(origin_status: 'unverified')
      end
      Legion::Settings.with_overlay(extensions: { github: { technical_events: { excluded_changes: ["#{repository.downcase}#1"] } } }) do
        expect(read_origin(event)).to include(origin_reason: 'excluded')
      end
      Legion::Settings.with_overlay(extensions: { github: { technical_events: { history_commits: 13 } } }) do
        expect(read_origin(event)).to include(origin_reason: 'changed_policy')
      end
      cache.values.first[:checked_at] -= policy[:origin_ttl_seconds]
      expect(read_origin(event)).to include(origin_reason: 'expired')
      expect(requests.size).to eq(1)
      responses << { issue: issue(updatedAt: '2026-01-01T06:00:00Z') }
      expect(client.recheck_technical_origin(parent_id: task.id)).to include(success: false, origin_reason: 'changed_revision')
      expect(read_origin(event)).to include(origin_status: 'unverified')
    end

    it 'uses a bounded read to confirm a pull request and binds its evidence to the same parent only' do
      event = complete_legacy(kind: :pull)
      responses << { pullRequest: pull } << evidence
      expect(client.recheck_technical_origin(parent_id: task.id)).to include(origin_status: 'screened')
      expect(read_origin(event)).to include(origin_status: 'screened')
      expect(reader.read(event: event, parent_id: task.id + 1, tenant_id: nil)).to include(origin_reason: 'missing')
      expect(requests.map { |q| q[:query].split[1].split('(').first }).to eq(%w[Origin Evidence])
    end

    it 'rechecks a historical pull request without changed_paths' do
      responses << page(pulls: [pull]) << evidence
      payload = collect
      event = payload[:events].first
      event.delete(:origin_status)
      event.delete(:origin_policy)
      event.delete(:changed_paths)
      task.update(status: 'task.completed', results: Legion::JSON.dump(payload))
      requests.clear

      responses << { pullRequest: pull } << evidence
      expect(client.recheck_technical_origin(parent_id: task.id)).to include(origin_status: 'screened')
      expect(read_origin(event)).to include(origin_status: 'screened', origin_reason: 'rechecked')
    end

    it 'never upgrades a generated pull, changed head or missing task' do
      event = complete_legacy(kind: :pull)
      responses << { pullRequest: pull } << evidence(history: [revision(oid: 'f' * 40, checks: [], message: 'Add GAIA')])
      expect(client.recheck_technical_origin(parent_id: task.id)).to include(origin_status: 'unverified', origin_reason: 'excluded')
      expect(client.recheck_technical_origin(parent_id: task.id)).to include(origin_reason: 'excluded')
      expect(requests.size).to eq(2)
      cache.clear
      responses << { pullRequest: pull(headRefOid: 'e' * 40) }
      expect(client.recheck_technical_origin(parent_id: task.id)).to include(origin_reason: 'changed_revision')
      expect(read_origin(event)).to include(origin_status: 'unverified')
      expect(client.recheck_technical_origin(parent_id: new_task.id)).to include(origin_reason: 'invalid_parent')
      expect(requests.size).to eq(3)
    end

    it 'rechecks policy against current typed observations without trusting a caller-supplied status' do
      responses << page(issues: [issue])
      event = collect[:events].first
      expect(read_origin(event)).to include(origin_status: 'screened', origin_reason: 'collector')
      expect(read_origin(event.except(:origin_policy))).to include(origin_status: 'unverified')
      Legion::Settings.with_overlay(extensions: { github: { technical_events: { excluded_changes: ['other/sample#1'] } } }) do
        expect(read_origin(event)).to include(origin_status: 'screened')
      end
      Legion::Settings.with_overlay(extensions: { github: { technical_events: { excluded_authors: ['CONTRIBUTOR'] } } }) do
        expect(read_origin(event)).to include(origin_status: 'unverified', origin_reason: 'excluded')
      end
      expect(requests.size).to eq(1)
    end
  end

  it 'resumes the next edge after acknowledgement and never advances another tenant' do
    responses << page(issues: [issue, issue(number: 3)]) << page(issues: [issue(number: 3)]) << page(issues: [issue])
    result = collect
    expect(collect).to eq(result)
    expect(collect(source: new_task)).to include(status: 'task.skipped', reason: :in_progress)
    task.update(status: 'task.completed', results: Legion::JSON.dump(result))
    expect(collect(source: new_task)[:events].first[:number]).to eq(3)
    expect(requests.last[:variables][:issues]).to eq('cursor-1')
    expect(collect(source: new_task(tenant: 'other'))[:events].first[:number]).to eq(1)
    expect(requests.last[:variables][:issues]).to be_nil
    expect(feed.count).to eq(2)
  end

  it 'interrupts a historical scan for new work, resumes the old cursor and never delivers the new revision twice' do
    policy[:refresh_every] = 2
    first = issue(number: 1, updatedAt: (date - 30).iso8601)
    second = issue(number: 2, updatedAt: (date - 60).iso8601)
    third = issue(number: 3, updatedAt: (date - 90).iso8601)
    fresh = issue(number: 4, updatedAt: (date + 20).iso8601)
    pages = [[first, second, third], [fresh, first, second], [second, third], [first, second, third], [third], [fresh, first]]
    received = pages.each_with_index.filter_map do |items, index|
      allow(date).to receive(:httpdate).and_return((date + (120 * index)).httpdate)
      responses << page(issues: items)
      row = new_task
      result = collect(source: row)
      row.update(status: result.fetch(:status, 'task.completed'), results: Legion::JSON.dump(result))
      result[:events].first&.fetch(:number)
    end
    expect(received).to eq([1, 4, 2, 3])
    expect(requests.map { |request| request.dig(:variables, :issues) }).to eq([nil, nil, 'cursor-1', 'cursor-4', 'cursor-2', nil])
  end

  it 'accepts existing checkpoints without new scan counters' do
    checkpoint = { issues: { after: 'cursor-1', before: (date - 1).iso8601 } }
    feed.create(tenant_id: '', repository: repository, checkpoint: Legion::JSON.dump(checkpoint))
    responses << page(issues: [issue(number: 2)])
    expect(collect.fetch(:events).first[:number]).to eq(2)
    expect(requests.first.dig(:variables, :issues)).to eq('cursor-1')
  end

  it 'prevents an older delivery from spending a new revision after a later scheduled receipt' do
    first = scheduled_task(slot: 1)
    second = scheduled_task(slot: 2)
    third = scheduled_task(slot: 3)
    responses << page(issues: [issue, issue(number: 2)]) << page(issues: [issue(number: 2)])
    result = collect(source: second, schedule_id: 100, occurrence_id: 4)
    expect(collect(source: second)).to eq(result)
    expect(collect(source: third)).to include(status: 'task.skipped', reason: :in_progress)
    second.update(status: 'task.completed', results: Legion::JSON.dump(result))
    before = feed.first.values
    expect(collect(source: first, schedule_id: 2, occurrence_id: 99)).to include(status: 'task.skipped', reason: :superseded, skip_if_queued: true)
    expect(collect(source: scheduled_task(slot: 2))).to include(status: 'task.skipped', reason: :superseded)
    expect(feed.first.values).to eq(before)
    expect(requests.size).to eq(1)
    expect(collect(source: third)[:events].first[:number]).to eq(2)
    expect(requests.last[:variables][:issues]).to eq('cursor-1')
  end

  it 'keeps ordinary polls unbound and refuses a synthetic attempt schema' do
    source = scheduled_task(slot: 7, overlap_policy: 'allow_one_stale', tenant: 'project')
    expect(Legion::Data::Model::Task.columns).not_to include(:execution_token, :attempt_id)
    [{ execution_token: 'current' }, { attempt_id: 3 }].each do |fields|
      expect { source.update(fields) }.to raise_error(Sequel::MassAssignmentRestriction)
    end
    expect(runner).to receive(:task_update).with(source.id, 'task.running', tenant_id: 'project') do
      expect(requests).to be_empty
      source.update(status: 'task.running')
      true
    end
    responses << page(issues: [issue])
    result = collect(source: source, execution_token: 'untrusted', attempt_id: 1, tenant_id: 'other')
    expect(result[:events].first[:number]).to eq(1)
    expect(collect(source: source)).to eq(result)
    expect(requests.size).to eq(1)
    expect(feed.first.pending).not_to include('current', 'untrusted', 'execution_token')
  end

  it 'leaves an already running original in progress if a delayed copy sees a later checkpoint' do
    source = scheduled_task(slot: 1).update(status: 'task.running')
    responses << page
    expect(collect(source: scheduled_task(slot: 2))).to include(reason: :no_changes)
    saved = feed.first.values.dup
    expect(collect(source: source)).to include(status: 'task.running', events: [], reason: :superseded)
    expect(requests.size).to eq(1)
    expect(feed.first.values).to eq(saved)
  end

  it 'leaves a competing running task alone after the host declines a stale claim' do
    source = scheduled_task(slot: 6, overlap_policy: 'allow_one_stale', tenant: 'project')
    allow(runner).to receive(:task_update) do
      source.update(status: 'task.running')
      { changed: false, status: 'task.skipped' }
    end
    expect(collect(source: source)).to include(status: 'task.running', reason: :superseded, events: [])
    expect(requests).to be_empty
    expect(feed.count).to eq(0)
  end

  it 'preserves a running delivery when a different task holds the pending event' do
    responses << page(issues: [issue])
    expect(collect(source: scheduled_task(slot: 4))[:events].size).to eq(1)
    saved = feed.first.values.dup
    source = scheduled_task(slot: 5).update(status: 'task.running')
    expect(collect(source: source)).to include(status: 'task.running', reason: :in_progress, events: [])
    expect(feed.first.values).to eq(saved)
    expect(requests.size).to eq(1)
  end

  it 'leaves an unmarked schedule or a standalone task on the normal runner lifecycle' do
    expect(runner).not_to receive(:task_update)
    responses << page << page << page
    [new_task, scheduled_task(slot: 1), scheduled_task(slot: 2, overlap_policy: 'forbid')].each do |row|
      expect(collect(source: row, overlap_policy: 'allow_one_stale')).to include(reason: :no_changes)
    end
  end

  it 'does not make a GitHub request after the host rejects the running transition or the row loses its scope' do
    source = scheduled_task(slot: 1, overlap_policy: 'allow_one_stale', tenant: 'project')
    expect(runner).to receive(:task_update).and_return({ changed: false, status: 'task.cancelled' })
    expect(collect(source: source)).to include(reason: :superseded)
    expect(runner).to receive(:task_update) do
      source.update(status: 'task.running', tenant_id: 'different')
      true
    end
    expect(collect(source: source)).to include(reason: :superseded)
    expect(requests).to be_empty
    expect(feed.count).to eq(0)
  end

  it 'ignores a late response after the source loses ownership during the read' do
    changes = [{ cancelled_at: date }, { status: 'task.failed' }, { tenant_id: 'other' }, { payload: Legion::JSON.dump({ schedule_id: 1, occurrence_id: 99 }) },
               { function_args: Legion::JSON.dump({ repository: 'LegionIO/legion-settings' }) }]
    changes.each do |fields|
      source = scheduled_task(slot: 7, overlap_policy: 'allow_one_stale', tenant: 'project')
      allow(runner).to receive(:task_update) do
        source.update(status: 'task.running')
        true
      end
      responses << lambda do
        source.update(fields)
        page(issues: [issue])
      end
      result = collect(source: source)
      expect(result).to include(events: [])
      expect(result[:status]).to eq(source.status == 'task.running' && !source.cancelled_at ? 'task.running' : 'task.skipped')
      expect(feed.count).to eq(0)
    end
  end

  it 'does not advance a committed cursor after an unmarked scheduled task changes while reading' do
    responses << page
    expect(collect(source: scheduled_task(slot: 4))).to include(reason: :no_changes)
    saved = feed.first.values.dup
    source = scheduled_task(slot: 5)
    responses << lambda do
      source.update(status: 'task.running')
      page
    end
    expect(collect(source: source)).to include(status: 'task.running', reason: :superseded)
    expect(feed.first.values).to eq(saved)
  end

  it 'reuses the winning pending event when another copy of the same task finishes its read first' do
    source = scheduled_task(slot: 4, overlap_policy: 'allow_one_stale', tenant: 'project')
    allow(runner).to receive(:task_update) do
      source.update(status: 'task.running')
      true
    end
    winner = nil
    responses << lambda do
      winner = collect(source: source)
      page(issues: [issue(number: 2)])
    end
    responses << page(issues: [issue])
    receipt = collect(source: source)
    expect(receipt).to eq(winner)
    expect(receipt[:events].first[:number]).to eq(1)
    expect(collect(source: source)).to eq(winner)
    expect(requests.size).to eq(2)
    expect(feed.first.values).to include(generation: 1, pending_task_id: source.id)
  end

  it 'returns an untracked result without opening task or feed storage when Data is disconnected' do
    allow(runner).to receive(:data_connected?).and_return(false)
    expect(Legion::Data::Model::Task).not_to receive(:where)
    expect(feed).not_to receive(:where)
    expect(runner.collect(repository: repository, task_id: 10)).to include(status: 'task.skipped', reason: :untracked_task, skip_if_queued: true)
    expect(requests).to be_empty
  end

  it 'propagates unconfirmed updates without recording the occurrence or calling GitHub' do
    source = scheduled_task(slot: 1, overlap_policy: 'allow_one_stale')
    expect(runner).to receive(:task_update).and_return(nil)
    expect { collect(source: source) }.to raise_error(Legion::Extensions::Github::Error, /running task/)
    expect(requests).to be_empty
    expect(feed.count).to eq(0)
  end

  it 'keeps the scheduled position after idle and manual polls without suppressing an independent schedule' do
    responses << page << page << page << page
    expect(collect(source: scheduled_task(slot: 20))).to include(reason: :no_changes)
    expect(collect(source: new_task, schedule_id: 1, occurrence_id: 50)).to include(reason: :no_changes)
    expect(collect(source: scheduled_task(slot: 19))).to include(reason: :superseded)
    expect(collect(source: scheduled_task(slot: 19, tenant: 'other'))).to include(reason: :no_changes)
    expect(collect(source: scheduled_task(slot: 2, schedule: 2))).to include(reason: :no_changes)
    expect(requests.size).to eq(4)
  end

  it 'honors earlier versions of a saved scheduled receipt and never skips its unconsumed successor' do
    previous = scheduled_task(slot: 20)
    event = { event_id: 'opaque-earlier-receipt' }
    previous.update(status: 'task.completed', results: Legion::JSON.dump({ success: true, repository: repository, events: [event] }))
    feed.create(tenant_id: '', repository: repository, pending_task_id: previous.id,
                pending: Legion::JSON.dump({ event: event, checkpoint: { issues: { after: 'old-cursor', before: (date - 1).iso8601 } } }))
    expect(collect(source: scheduled_task(slot: 15))).to include(reason: :superseded)
    expect(requests).to be_empty
    responses << page(issues: [issue])
    expect(collect(source: scheduled_task(slot: 21))[:events].first[:number]).to eq(1)
    expect(requests.first[:variables][:issues]).to eq('old-cursor')
  end

  it 'keeps the same occurrence eligible after a failed delivery or unsuccessful source query' do
    first = scheduled_task(slot: 5)
    replacement = scheduled_task(slot: 5)
    responses << page(issues: [issue]) << page(visibility: 'PRIVATE') << page(issues: [issue])
    receipt = collect(source: first)
    first.update(status: 'task.failed')
    expect { collect(source: replacement) }.to raise_error(Legion::Extensions::Github::Error)
    expect(collect(source: replacement)).to eq(receipt)
    expect(requests.size).to eq(3)
  end

  it 'rejects invalid occurrence coordinates in a stored payload before acquiring a page' do
    expect { collect(source: scheduled_task(slot: '20')) }.to raise_error(ArgumentError, /schedule and occurrence/)
    expect { collect(source: scheduled_task(slot: 1, schedule: nil)) }.to raise_error(ArgumentError, /schedule and occurrence/)
    expect(requests).to be_empty
    expect(feed.count).to eq(0)
  end

  it 'rejects bounds that would starve historical work or exceed GitHub page limits' do
    { history_commits: 101, history_episodes: 0, refresh_every: 1 }.each do |key, value|
      original = policy.fetch(key)
      policy[key] = value
      expect { collect }.to raise_error(ArgumentError, /#{key}/)
      policy[key] = original
    end
    expect(feed.count).to eq(0)
    expect(requests).to be_empty
  end

  it 'revisits failed work with no receipt and refuses to advance a mismatched success' do
    responses << page(issues: [issue]) << page(issues: [issue])
    result = collect
    task.update(status: 'task.failed')
    replacement = new_task
    expect(collect(source: replacement)).to eq(result)
    replacement.update(status: 'task.completed', results: Legion::JSON.dump({ success: true }))
    expect { collect(source: new_task) }.to raise_error(Legion::Extensions::Github::Error, /matching technical receipt/)
    expect(requests.size).to eq(2)
  end

  it 'continues beyond filtered pages and includes the exact boundary once' do
    responses << page(issues: [issue(title: 'GAIA self review')], more: true) << page(issues: [issue(updatedAt: date.iso8601)])
    expect(collect).to include(status: 'task.skipped', events: [])
    expect(collect(source: new_task)).to include(status: 'task.skipped')
    expect(requests.last[:variables][:issues]).to eq('cursor-1')

    boundary = issue(updatedAt: date.iso8601)
    allow(date).to receive(:httpdate).and_return((date + 10).httpdate)
    responses << page(issues: [boundary]) << page(issues: [boundary]) << page(issues: [boundary.merge(updatedAt: (date + 11).iso8601)])
    confirmed = new_task
    result = collect(source: confirmed)
    expect(result[:events].first[:revision]).to eq(boundary[:updatedAt])
    confirmed.update(status: 'task.completed', results: Legion::JSON.dump(result))
    expect(collect(source: new_task)).to include(status: 'task.skipped')
    allow(date).to receive(:httpdate).and_return((date + 12).httpdate)
    changed = collect(source: new_task)[:events].first
    expect(changed[:source_id]).to eq(result[:events].first[:source_id])
    expect(changed[:event_id]).not_to eq(result[:events].first[:event_id])
  end

  it 'reserves a turn for merges during sustained issue activity without replaying a PR edit' do
    responses << page(issues: [issue, issue(number: 4)], pulls: [pull])
    result = collect
    task.update(status: 'task.completed', results: Legion::JSON.dump(result))
    second = new_task
    responses << page(issues: [issue(number: 4)], pulls: [pull]) << evidence
    merge = collect(source: second)
    expect(merge[:events].first[:kind]).to eq('merged_pull_request')
    second.update(status: 'task.completed', results: Legion::JSON.dump(merge))
    responses << page(pulls: [pull(updatedAt: date.iso8601)])
    expect(collect(source: new_task)).to include(status: 'task.skipped', events: [])
  end

  it 'does not save a cursor after a visibility change or a mismatched head' do
    responses << page(visibility: 'PRIVATE') << page(pulls: [pull])
    wrong = evidence
    wrong[:pullRequest][:headRefOid] = merge_sha
    responses << wrong
    expect { collect }.to raise_error(Legion::Extensions::Github::Error, /public repository/)
    expect { collect }.to raise_error(Legion::Extensions::Github::Error, /revision changed/)
    expect(feed.count).to eq(0)
  end

  it 'does not let an overlapping response overwrite a newer checkpoint' do
    responses << page
    expect(collect).to include(status: 'task.skipped')
    earlier = feed.first
    later = feed.first
    updates = { checkpoint: {}, advanced: { issues: { after: 'new' } }, event: nil, task_id: task.id }
    expect(later.claim(**updates)).to be(true)
    expect(earlier.claim(**updates, advanced: {})).to be(false)
    expect(Legion::JSON.load(earlier.refresh.checkpoint)).to eq(updates[:advanced])
  end
end
