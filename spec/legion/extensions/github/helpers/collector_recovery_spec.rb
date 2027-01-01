# frozen_string_literal: true

require 'support/technical_events'

RSpec.describe 'GitHub collector recovery classification' do
  include TechnicalEventsFixture

  around { |example| TechnicalEventsFixture.with_data { example.run } }

  let(:runner) { Object.new.extend(Legion::Extensions::Github::Runners::TechnicalEvents) }
  let(:repository) { 'LegionIO/legion-data' }
  let(:policy) { Legion::Extensions::Github.default_settings.fetch(:technical_events).merge(enabled: true) }
  let(:feed) { Legion::Extensions::Github::Data::Model::GithubTechnicalFeed }
  let!(:source) do
    owner = Legion::Data::Model::Extension.where(namespace: 'Legion::Extensions::Github').first
    owner.update(exchange: 'lex.github', active: true)
    registered = Legion::Data::Model::Runner.create(extension_id: owner.id, name: 'technical_events',
                                                    namespace: 'Legion::Extensions::Github::Runners::TechnicalEvents',
                                                    routing_key: 'lex.github.runners.technical_events', active: true)
    Legion::Data::Model::Function.create(runner_id: registered.id, name: 'collect', active: true, remote_invocable: true)
  end

  before do
    allow(runner).to receive_messages(settings:        { technical_events:   policy,
                                                         collector_recovery: Legion::Extensions::Github.default_settings[:collector_recovery] },
                                      data_connected?: true)
  end

  def scheduled_source_task(repository: self.repository, status: 'task.queued', tenant: nil, results: nil, **)
    envelope = { function_id: source.id, function: 'collect', runner_class: 'Legion::Extensions::Github::Runners::TechnicalEvents',
                 schedule_id: 11, occurrence_id: 19 }
    Legion::Data::Model::Task.create(function_id: source.id, function_args: Legion::JSON.dump({ repository: repository }),
                                     payload: Legion::JSON.dump(envelope), status: status, tenant_id: tenant,
                                     results: results, created: Time.now - 1200)
  end

  def pending_feed(task:, event: { event_id: 'retained-event', revision: 'a' * 40 }, **)
    feed.create(tenant_id: task[:tenant_id].to_s, repository: repository, pending_task_id: task.id,
                pending: Legion::JSON.dump({ event: event, checkpoint: {} }), checkpoint: Legion::JSON.dump({}))
  end

  it 'holds a nonterminal pending source without replacing its retained identity' do
    task = scheduled_source_task
    retained = pending_feed(task: task)
    before = [task.values.dup, retained.values.dup, Legion::Data::Model::Task.count]

    report = runner.recover_collectors(limit: 1)

    expect(report).to include(status: :held, recovered: 0, reason: :retained_root_resume_unavailable)
    expect(report[:operations]).to contain_exactly(include(task_id: task.id, disposition: :held, reason: :retained_root_resume_unavailable))
    expect([task.refresh.values, retained.refresh.values, Legion::Data::Model::Task.count]).to eq(before)
  end

  it 'acknowledges a committed owned source receipt without sending another task' do
    event = { event_id: 'retained-event', revision: 'a' * 40 }
    result = { success: true, repository: repository, events: [event] }
    task = scheduled_source_task(status: 'task.completed', results: Legion::JSON.dump(result))
    retained = pending_feed(task: task, event: event)
    before = [task.values.dup, retained.values.dup, Legion::Data::Model::Task.count]

    report = runner.recover_collectors(limit: 1)

    expect(report[:operations]).to contain_exactly(include(task_id: task.id, disposition: :acknowledged,
                                                           reason: :source_receipt_committed))
    expect([task.refresh.values, retained.refresh.values, Legion::Data::Model::Task.count]).to eq(before)
  end

  it 'reports a stale scheduled source with no feed as held rather than creating a replacement task' do
    task = scheduled_source_task
    before = [task.values.dup, Legion::Data::Model::Task.count, feed.count]

    report = runner.recover_collectors(limit: 1)

    expect(report[:operations]).to contain_exactly(include(task_id: task.id, disposition: :unsubmitted,
                                                           reason: :retained_root_resume_unavailable))
    expect([task.refresh.values, Legion::Data::Model::Task.count, feed.count]).to eq(before)
  end

  it 'ignores a generic source task without a retained scheduled origin and rejects an invalid limit' do
    Legion::Data::Model::Task.create(function_id: source.id, function_args: Legion::JSON.dump({ repository: repository }),
                                     status: 'task.queued', created: Time.now - 1200)

    expect(runner.recover_collectors(limit: 1)).to include(inspected: 0, operations: [], reason: :no_pending_recovery)
    expect { runner.recover_collectors(limit: 0) }.to raise_error(ArgumentError)
  end
end
