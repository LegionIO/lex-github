# frozen_string_literal: true

require 'support/github_workflow'
require 'legion/extensions/github/workflow/github_eval'
require 'legion/workflow/loader'

RSpec.describe Legion::Extensions::Github::Workflow::GithubEval do
  include GithubWorkflowFixture

  around { |example| GithubWorkflowFixture.with_data { example.run } }

  let!(:source) do
    workflow_function(extension: 'github', namespace: described_class::SOURCE, runner: 'technical_events', function: 'collect')
  end
  let!(:recovery) do
    Legion::Data::Model::Function.create(runner_id: source[:runner_id], name: 'recover_collectors', active: true, remote_invocable: true)
  end
  let!(:target) do
    workflow_function(extension: 'eval_canary', namespace: described_class::TARGET, runner: 'technical', function: 'evaluate_change')
  end

  def retained_rows
    [Legion::Data::Model::Chain.order(:id).map(&:values), Legion::Data::Model::Relationship.order(:id).map(&:values),
     Legion::Extensions::Scheduler::Data::Model::Schedule.order(:id).map(&:values), Legion::Data::Model::Task.order(:id).map(&:values),
     Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.order(:id).map(&:values)]
  end

  if Legion::Workflow::Loader.public_method_defined?(:preview)
    it 'inspects and previews without Synapse, storage changes or activation' do
      before = retained_rows
      expect(described_class.new(mode: :status).call).to include(success: true, status: :absent, changed: false)
      report = described_class.new(mode: :history, limit: 2).call
      expect(report[:issue_reviews]).to eq(available: false, reason: :issue_reviews_unavailable, reviews: [])
      preview = described_class.new(mode: :enable, dry_run: true).call
      expect(described_class.new(mode: :enable, dry_run: true).call).to eq(preview)
      expect(preview).to include(success: true, dry_run: true, changed: false)
      expect(preview[:definition_digest]).to match(/\A[0-9a-f]{64}\z/)
      expect { described_class.new(mode: :enable).call }.to raise_error(described_class::Conflict, /prerequisite/i)
      expect(retained_rows).to eq(before)
    end

    it 'preserves an unconverted edge when the native Loader cannot adopt its identity' do
      edge = Legion::Data::Model::Relationship.create(name: described_class::NAME, trigger_id: source.id, action_id: target.id,
                                                      relationship_type: 'technical_canary', allow_new_chains: true,
                                                      active: true, status: 'active', delay: 0)
      before = retained_rows
      result = described_class.new(mode: :enable, dry_run: true).call(relationship_ids: [edge.id])
      expect(result).to include(success: false, changed: false)
      expect(result[:conflicts]).to include(include(reason: :relationship_identity_conflict))
      expect { described_class.new(mode: :disable).call }.to raise_error(described_class::Conflict, /prerequisite/i)
      expect(retained_rows).to eq(before)
    end

    it 'refuses duplicate endpoints and invalid history limits before any write' do
      expect { described_class.new(mode: :status, limit: 1) }.to raise_error(described_class::Conflict)
      expect { described_class.new(mode: :history, limit: 0) }.to raise_error(described_class::Conflict)
      workflow_function(extension: 'github', namespace: described_class::SOURCE, runner: 'technical_events_duplicate', function: 'collect')
      before = retained_rows
      expect { described_class.new(mode: :status).call }.to raise_error(described_class::Conflict, /one registered runner/)
      expect(retained_rows).to eq(before)
    end

    it 'keeps the last matching evaluation distinct from a later quiet poll and a mismatched child' do
      repository = 'LegionIO/legion-data'
      chain = Legion::Data::Model::Chain.create(name: described_class::NAME, active: true)
      edge = Legion::Data::Model::Relationship.create(name: described_class::NAME, trigger_id: source.id, action_id: target.id,
                                                      chain_id: chain.id, relationship_type: 'chain', allow_new_chains: false,
                                                      active: true, status: 'active', delay: 0)
      schedule = Legion::Extensions::Scheduler::Data::Model::Schedule.create(
        name: "#{described_class::NAME}/#{repository}", function_id: source.id, interval: 120, active: true,
        interval_basis: 'scheduled', overlap_policy: 'forbid', misfire_policy: 'coalesce',
        payload: Legion::JSON.dump({ repository: repository }), context: Legion::JSON.dump({ chain_id: chain.id })
      )
      event = { repository: repository, event_id: 'retained:revision', revision: 'revision' }
      receipt = { success: true, repository: repository, events: [event] }
      original = Legion::Data::Model::Task.create(function_id: source.id, status: 'task.completed',
                                                  function_args: Legion::JSON.dump({ repository: repository }), results: Legion::JSON.dump(receipt),
                                                  payload: Legion::JSON.dump({ chain_id: chain.id }))
      child = Legion::Data::Model::Task.create(function_id: target.id, parent_id: original.id, relationship_id: edge.id,
                                               status: 'task.completed', function_args: Legion::JSON.dump(receipt),
                                               payload: Legion::JSON.dump({ options: { chain_id: chain.id } }))
      grade = event.merge(success: true, status: 'task.completed', task_id: child.id, parent_id: original.id, relationship_id: edge.id)
      child.update(results: Legion::JSON.dump(grade))
      mismatched = Legion::Data::Model::Task.create(function_id: target.id, parent_id: original.id, relationship_id: edge.id,
                                                    status: 'task.completed', function_args: Legion::JSON.dump(receipt),
                                                    payload: Legion::JSON.dump({ chain_id: chain.id }))
      mismatched.update(results: Legion::JSON.dump(grade.merge(task_id: mismatched.id, revision: 'different')))
      partial = receipt.merge(events: [{ repository: repository }])
      incomplete = Legion::Data::Model::Task.create(function_id: source.id, status: 'task.completed',
                                                    function_args: Legion::JSON.dump({ repository: repository }), results: Legion::JSON.dump(partial),
                                                    payload: Legion::JSON.dump({ chain_id: chain.id }))
      incomplete_child = Legion::Data::Model::Task.create(function_id: target.id, parent_id: incomplete.id, relationship_id: edge.id,
                                                          status: 'task.completed', function_args: Legion::JSON.dump(partial),
                                                          payload: Legion::JSON.dump({ chain_id: chain.id }))
      incomplete_child.update(results: Legion::JSON.dump({ repository: repository, event_id: nil, revision: nil, status: 'task.completed',
                                                           task_id: incomplete_child.id, parent_id: incomplete.id, relationship_id: edge.id }))
      quiet = Legion::Data::Model::Task.create(function_id: source.id, status: 'task.skipped',
                                               function_args: Legion::JSON.dump({ repository: repository }),
                                               results: Legion::JSON.dump({ success: true, events: [] }), payload: Legion::JSON.dump({ chain_id: chain.id }))
      [original, incomplete, quiet].each do |task|
        Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.create(
          schedule_id: schedule.id, task_id: task.id, occurrence_key: "retained/#{task.id}",
          scheduled_at: Time.now, recorded_at: Time.now, status: 'recorded'
        )
      end
      before = retained_rows
      row = described_class.new(mode: :history).call[:schedules].first
      expect(row).to include(poll_task_id: quiet.id, poll_status: 'task.skipped', source_task_id: original.id,
                             evaluation_task_id: child.id, evaluation_status: 'task.completed')
      expect(retained_rows).to eq(before)
    end

    it 'refuses inactive or cross-tenant registrations without changing native state' do
      before = retained_rows
      target.update(active: false)
      expect { described_class.new(mode: :status).call }.to raise_error(described_class::Conflict, /Inactive registration/)
      target.update(active: true, tenant_id: 'other-tenant')
      expect { described_class.new(mode: :enable, dry_run: true).call }.to raise_error(described_class::Conflict, /Different tenant/)
      expect(retained_rows).to eq(before)
    end

    it 'withdraws a converted graph through native owners while retaining IDs, definitions and pending history' do
      repository = 'LegionIO/legion-data'
      chain = Legion::Data::Model::Chain.create(name: described_class::NAME, active: true)
      edge = Legion::Data::Model::Relationship.create(name: described_class::NAME, trigger_id: source.id, action_id: target.id,
                                                      chain_id: chain.id, relationship_type: 'chain', allow_new_chains: false,
                                                      active: true, status: 'active', delay: 0)
      schedule = Legion::Extensions::Scheduler::Data::Model::Schedule.create(
        name: "#{described_class::NAME}/#{repository}", function_id: source.id, interval: 120, active: true,
        interval_basis: 'scheduled', overlap_policy: 'forbid', misfire_policy: 'coalesce',
        payload: Legion::JSON.dump({ repository: repository }), context: Legion::JSON.dump({ chain_id: chain.id })
      )
      original = schedule.values.slice(:id, :created, :last_run, :definition_version)
      before = retained_rows
      expect { described_class.new(mode: :disable).call(expected_revision: 'stale') }.to raise_error(described_class::Conflict, /revision conflict/)
      expect(retained_rows).to eq(before)
      expect(described_class.new(mode: :disable).call).to include(success: true, status: :disabled, changed: true, relationship_id: edge.id)
      expect(chain.refresh[:active]).to be(false)
      expect(edge.refresh[:active]).to be(false)
      expect(schedule.refresh.values).to include(original.merge(active: false))
      expect(described_class.new(mode: :disable).call).to include(success: true, changed: false, relationship_id: edge.id)
    end
  else
    it 'reports the unavailable native workflow API on the released development Host' do
      before = retained_rows
      expect { described_class.new(mode: :status).call }.to raise_error(described_class::Conflict, /Native workflow preview/)
      expect(retained_rows).to eq(before)
    end
  end
end
