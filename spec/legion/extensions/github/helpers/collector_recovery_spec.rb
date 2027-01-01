# frozen_string_literal: true

require 'support/github_workflow'

RSpec.describe 'GitHub collector recovery classification' do
  include GithubWorkflowFixture

  around { |example| GithubWorkflowFixture.with_data { example.run } }

  let(:runner) { Legion::Extensions::Github::Runners::TechnicalEvents }
  let(:repository) { 'LegionIO/legion-data' }
  let!(:source) do
    workflow_function(extension: 'github', namespace: 'Legion::Extensions::Github::Runners::TechnicalEvents',
                      runner: 'technical_events', function: 'collect')
  end

  def retained_intent(status:, admitted: true, **)
    at = Time.now - 1200
    schedule = Legion::Extensions::Scheduler::Data::Model::Schedule.create(name: "retained/#{status}", function_id: source.id,
                                                                           interval: 120, active: true, definition_version: 1,
                                                                           interval_basis: 'scheduled', overlap_policy: 'allow_one_stale',
                                                                           misfire_policy: 'coalesce', payload: Legion::JSON.dump({ repository: repository }),
                                                                           context: Legion::JSON.dump({}))
    task = Legion::Data::Model::Task.create(function_id: source.id, function_args: Legion::JSON.dump({ repository: repository }),
                                            status: 'task.queued', created: at, tenant_id: nil)
    occurrence = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.create(
      schedule_id: schedule.id, task_id: task.id, occurrence_key: "retained/#{status}", scheduled_at: at, recorded_at: at, status: 'recorded'
    )
    envelope = { function_id: source.id, function: 'collect', runner_class: 'Legion::Extensions::Github::Runners::TechnicalEvents',
                 args: { repository: repository }, schedule_id: schedule.id, occurrence_id: occurrence.id, definition_version: 1,
                 routing_key: 'lex.github.runners.technical_events.collect', runner_routing_key: 'lex.github.runners.technical_events.collect' }
    Legion::Data::Model::Task.where(id: task.id).update(payload: Legion::JSON.dump(envelope))
    task.refresh
    return task unless admitted

    Legion::Extensions::Scheduler::Data::Model::ScheduleCollectorRecovery.create(
      task_id: task.id, schedule_id: schedule.id, occurrence_id: occurrence.id,
      original_task: Legion::JSON.dump(task.values.slice(:id, :function_id, :function_args, :tenant_id, :status)),
      original_occurrence: Legion::JSON.dump({ slot_id: occurrence.id, slot_schedule_id: schedule.id }),
      envelope: task[:payload], status: status, reply_mode: 'republish', admitted_at: at,
      publication_started_at: status == 'admitted' ? nil : at,
      publication_result: status == 'published' ? Legion::JSON.dump({ accepted: true, status: 'confirmed' }) : nil
    )
  end

  it 'holds uncertain publication under its original identity and enforces the configured batch cap' do
    first = retained_intent(status: 'publishing')
    retained_intent(status: 'admitted')
    policy = Legion::Settings[:extensions][:github]
    allow(runner).to receive(:settings).and_return(policy.merge(collector_recovery: policy[:collector_recovery].merge(batch_size: 1)))
    before = Legion::Extensions::Scheduler::Data::Model::ScheduleCollectorRecovery.order(:id).map(&:values)
    report = runner.recover_collectors(limit: 100)
    expect(report[:operations]).to contain_exactly(include(task_id: first[:task_id], occurrence_id: first[:occurrence_id], disposition: :unknown))
    expect(report[:recovered]).to eq(0)
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleCollectorRecovery.order(:id).map(&:values)).to eq(before)
  end

  it 'returns a retained accepted publication without creating or resending work' do
    admission = retained_intent(status: 'published')
    before = [Legion::Data::Model::Task.count, Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.count, admission.values.dup]
    report = runner.recover_collectors(limit: 1)
    expect(report[:operations]).to include(include(task_id: admission[:task_id], disposition: :accepted, receipt: { accepted: true, status: 'confirmed' }))
    expect([Legion::Data::Model::Task.count, Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.count, admission.refresh.values]).to eq(before)
    admission.update(original_occurrence: Legion::JSON.dump({}))
    expect(runner.recover_collectors(limit: 1)[:operations]).to include(include(task_id: admission[:task_id], disposition: :unknown,
                                                                                reason: :original_identity_conflict))
  end

  it 'classifies a stalled original without creating an admission, task or replacement occurrence' do
    task = retained_intent(status: 'unsubmitted', admitted: false)
    before = [task.values.dup, Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.order(:id).map(&:values)]
    report = runner.recover_collectors(limit: 1)
    expect(report[:operations]).to include(include(task_id: task.id, disposition: :unsubmitted, reason: :native_recovery_submission_unavailable))
    expect(Legion::Extensions::Scheduler::Data::Model::ScheduleCollectorRecovery.count).to eq(0)
    expect([task.refresh.values, Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.order(:id).map(&:values)]).to eq(before)
  end
end
