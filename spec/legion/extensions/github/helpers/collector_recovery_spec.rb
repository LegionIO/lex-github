# frozen_string_literal: true

require 'support/github_workflow'
require 'legion/transport/in_process'

RSpec.describe 'GitHub collector recovery classification' do
  include TechnicalEventsFixture

  around { |example| GithubWorkflowFixture.with_data { example.run } }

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
    expect(report[:operations]).to contain_exactly(include(task_id: task.id, disposition: :held))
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

    expect(report[:operations]).to contain_exactly(include(task_id: task.id, disposition: :held))
    expect([task.refresh.values, Legion::Data::Model::Task.count, feed.count]).to eq(before)
  end

  it 'ignores a generic source task without a retained scheduled origin and rejects an invalid limit' do
    Legion::Data::Model::Task.create(function_id: source.id, function_args: Legion::JSON.dump({ repository: repository }),
                                     status: 'task.queued', created: Time.now - 1200)

    expect(runner.recover_collectors(limit: 1)).to include(inspected: 0, operations: [], reason: :no_pending_recovery)
    expect { runner.recover_collectors(limit: 0) }.to raise_error(ArgumentError)
  end

  if Gem.loaded_specs.fetch('lex-scheduler').version >= Gem::Version.new('0.4.12')
    context 'with the native Scheduler recovery receiver' do
      let(:scheduler) { Legion::Extensions::Scheduler::Client.new }
      let(:now) { Time.now.utc }
      let(:chain) { Legion::Data::Model::Chain.create(name: 'technical-recovery', active: true) }
      let(:schedule) do
        Legion::Extensions::Scheduler::Data::Model::Schedule.create(
          name: 'technical-recovery', function_id: source.id, interval: 60, active: true, created: now,
          payload: Legion::JSON.dump({ repository: repository }),
          context: Legion::JSON.dump({ chain_id: chain.id, tenant_id: nil, graph_revision: 'a' * 64 })
        )
      end
      let(:claim) { scheduler.send(:schedule_claim, schedule: schedule.values, scheduled_at: now, now: now, skip: false) }
      let(:original) { claim.fetch(:task) }
      let(:slot) { claim.fetch(:occurrence) }
      let(:deliveries) { [] }

      let(:session) { Legion::Transport::InProcess::Session.new.start }
      let(:channel) { session.create_channel }

      around { |example| Legion::Transport::Exchange.instance_cache.bind({}) { example.run } }

      before do
        queue = channel.queue_declare_without_recording_topology('github-recovery-spec')
        queue.bind('lex.github', routing_key: 'lex.github.runners.technical_events.#')
        queue.subscribe(manual_ack: false) { |_info, _properties, payload| deliveries << Legion::JSON.load(payload) }
        allow(Legion::Transport::Connection).to receive(:channel).and_return(channel)
        Legion::Settings.loader.settings[:data][:tenant_id] = nil
        @original_encryption = Legion::Settings[:transport][:messages][:encrypt]
        Legion::Settings[:transport][:messages][:encrypt] = false
      end

      after do
        Legion::Settings[:transport][:messages][:encrypt] = @original_encryption
        session.close
      end

      it 'resumes the original pre-publication source once and retains an accepted receipt after a cold client' do
        retained = pending_feed(task: original)
        before = [retained.values.dup, original.values.dup, Legion::Data::Model::Task.count]
        report = runner.recover_collectors(limit: 1)
        expect(report).to include(recovered: 1, reason: :original_source_dispatched)
        expect(report[:operations]).to contain_exactly(include(task_id: original.id, disposition: :dispatched,
                                                               submission: include(occurrence_id: slot.id, occurrence_key: slot[:occurrence_key])))
        expect(runner.recover_collectors(limit: 1)[:operations]).to contain_exactly(include(task_id: original.id, disposition: :accepted))
        expect(deliveries).to contain_exactly(include(task_id: original.id, args: { repository: repository }))
        expect([retained.refresh.values, original.refresh.values, Legion::Data::Model::Task.count]).to eq(before)
      end

      it 'recovers a stalled original without a pending feed instead of creating a fresh poll' do
        task = original
        before = [task.values.dup, Legion::Data::Model::Task.count, feed.count]
        observed_at = now + 1200
        allow(Time).to receive(:now).and_return(observed_at)
        expect(runner.recover_collectors(limit: 1)).to include(recovered: 1, reason: :original_source_dispatched)
        expect(runner.recover_collectors(limit: 1)[:operations]).to contain_exactly(include(task_id: task.id, disposition: :accepted))
        expect(deliveries).to contain_exactly(include(task_id: task.id, args: { repository: repository }))
        expect([task.refresh.values, Legion::Data::Model::Task.count, feed.count]).to eq(before)
      end

      it 'retains the actual first dispatch receipt if a later source read fails' do
        retained = pending_feed(task: original)
        other_task = scheduled_source_task(repository: 'LegionIO/legion-transport')
        other_feed = feed.create(tenant_id: '', repository: 'LegionIO/legion-transport', pending_task_id: other_task.id,
                                 pending: Legion::JSON.dump({ event: {}, checkpoint: {} }), checkpoint: '{}')
        before = [retained.values.dup, other_feed.values.dup, original.values.dup, other_task.values.dup, Legion::Data::Model::Task.count]
        allow(runner).to receive(:collector_classify_pending_feed).and_wrap_original do |classify, **arguments|
          raise Sequel::Error, 'retained reader unavailable' if arguments[:feed].id == other_feed.id

          classify.call(**arguments)
        end
        report = runner.recover_collectors(limit: 2)
        expect(report).to include(success: false, recovered: 1, reason: :collector_schema_unavailable)
        expect(report[:operations]).to contain_exactly(include(task_id: original.id, disposition: :dispatched))
        expect(deliveries).to contain_exactly(include(task_id: original.id))
        expect([retained.refresh.values, other_feed.refresh.values, original.refresh.values, other_task.refresh.values,
                Legion::Data::Model::Task.count]).to eq(before)
      end

      it 'holds another or missing native tenant scope without sending or losing retained evidence' do
        retained = pending_feed(task: original)
        before = [retained.values.dup, original.values.dup, Legion::Data::Model::Task.count]
        Legion::Settings.loader.settings[:data][:tenant_id] = 'another-tenant'
        expect(runner.recover_collectors(limit: 1)[:operations]).to contain_exactly(
          include(task_id: original.id, disposition: :held, reason: :tenant_scope_mismatch)
        )
        Legion::Settings.loader.settings[:data].delete(:tenant_id)
        expect(runner.recover_collectors(limit: 1)[:operations]).to contain_exactly(
          include(task_id: original.id, disposition: :held, reason: :tenant_scope_unavailable)
        )
        expect([retained.refresh.values, original.refresh.values, Legion::Data::Model::Task.count]).to eq(before)
        expect(deliveries).to be_empty
      end

      it 'keeps uncertain publication and the original feed held without another send' do
        retained = pending_feed(task: original)
        before = [retained.values.dup, original.values.dup, Legion::Data::Model::Task.count]
        allow(Legion::Transport::Publisher).to receive(:publish).and_return(status: :confirm_timeout, accepted: false)
        2.times do
          report = runner.recover_collectors(limit: 1)
          expect(report).to include(recovered: 0)
          expect(report[:operations]).to contain_exactly(include(task_id: original.id, disposition: :unknown))
        end
        expect(Legion::Transport::Publisher).to have_received(:publish).once
        expect([retained.refresh.values, original.refresh.values, Legion::Data::Model::Task.count]).to eq(before)
        expect(deliveries).to be_empty
      end

      it 'refuses a changed source and acknowledges a genuine completed receipt without publication' do
        event = { event_id: 'retained-event', revision: 'a' * 40 }
        retained = pending_feed(task: original, event: event)
        original.update(status: 'task.running')
        report = runner.recover_collectors(limit: 1)
        expect(report[:operations]).to contain_exactly(include(task_id: original.id, disposition: :held))
        original.update(status: 'task.completed', results: Legion::JSON.dump({ success: true, repository: repository, events: [event] }))
        expect(runner.recover_collectors(limit: 1)[:operations]).to contain_exactly(include(task_id: original.id, disposition: :acknowledged))
        expect(retained.refresh[:pending_task_id]).to eq(original.id)
        expect(deliveries).to be_empty
      end
    end
  end
end
