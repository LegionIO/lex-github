# frozen_string_literal: true

require 'support/technical_events'

RSpec.describe Legion::Extensions::Github::Helpers::CheckHistory do
  include TechnicalEventsFixture

  let(:policy) { Legion::Extensions::Github.default_settings.fetch(:technical_events) }
  let(:head_sha) { 'a' * 40 }
  let(:merge_sha) { 'b' * 40 }
  let(:first_sha) { 'c' * 40 }
  let(:second_sha) { 'd' * 40 }
  let(:earlier) { '2025-12-31T19:00:00Z' }
  let(:later) { '2025-12-31T21:00:00Z' }

  def failed(sha: first_sha, time: earlier, **)
    revision(oid: sha, checks: [check(oid: sha, conclusion: 'FAILURE', completedAt: time, **)])
  end

  def evaluate(**)
    pull = evidence(**).fetch(:pullRequest)
    described_class.new(policy: policy).evaluate(pull: Legion::JSON.load(Legion::JSON.dump(pull), symbolize_keys: false), head: head_sha)
  end

  it 'keeps the final grade separate from earlier consecutive failures and an observed recovery' do
    result = evaluate(history: [failed, failed(sha: second_sha, time: later)])
    expect(result[:checks]).to eq(passed: 1, failed: 0, pending: 0, skipped: 0)
    episode = {
      workflow_id: 'workflow-1', check_name: 'RSpec',
      failures: [{ sha: first_sha, completed_at: earlier, conclusion: 'FAILURE' }, { sha: second_sha, completed_at: later, conclusion: 'FAILURE' }],
      recovery: { sha: head_sha, completed_at: '2025-12-31T23:00:00Z' }
    }
    expect(result[:check_history]).to eq(total: 3, examined: 3, truncated: false, incomplete: false, episodes: [episode])
  end

  it 'marks missing or repeated revisions as gaps and never infers a recovery across them' do
    [failed, revision(oid: second_sha, checks: []), failed(sha: second_sha, workflow: 'other'),
     failed(sha: second_sha, event: 'schedule'), failed(sha: second_sha, isRequired: false)].each do |other|
      history = evaluate(history: [failed, other])[:check_history]
      expect(history[:incomplete]).to be(true)
      expect(history[:episodes].first[:failures].size).to eq(1)
      expect(history[:episodes].first[:recovery]).to be_nil
    end
  end

  it 'requires the same workflow, a later observed success and a complete check set' do
    [check(workflow: 'new'), check(completedAt: earlier), check(completedAt: '2026-01-01T01:00:00Z'), check(conclusion: 'SKIPPED')].each do |head|
      history = evaluate(history: [failed], checks: [head])[:check_history]
      expect(history[:episodes].first[:recovery]).to be_nil
    end
    truncated = evaluate(history: [failed], more: true)
    expect(truncated[:check_history]).to include(truncated: true, incomplete: true)
    expect(truncated).not_to have_key(:checks)
  end

  it 'retains the first recovery and separates later failures, limiting output to the largest recurring episode' do
    policy[:history_episodes] = 1
    recovered = revision(oid: second_sha, checks: [check(oid: second_sha, completedAt: later)])
    result = evaluate(history: [failed, recovered, failed(sha: 'e' * 40, time: '2025-12-31T22:00:00Z')],
                      checks:  [check(conclusion: 'TIMED_OUT')])
    expect(result.dig(:checks, :failed)).to eq(1)
    expect(result[:check_history]).to include(truncated: true, incomplete: false)
    episodes = result[:check_history][:episodes]
    expect(episodes.size).to eq(1)
    expect(episodes.first[:failures].map { |record| record[:sha] }).to eq(['e' * 40, head_sha])
    expect(episodes.first[:recovery]).to be_nil
  end

  it 'marks an older unobserved prefix without mutating the supplied commits' do
    pull = evidence(history: [failed]).fetch(:pullRequest)
    pull[:commits].merge!(totalCount: 40, pageInfo: { hasPreviousPage: true })
    input = Legion::JSON.load(Legion::JSON.dump(pull), symbolize_keys: false)
    before = Legion::JSON.dump(input)
    result = described_class.new(policy: policy).evaluate(pull: input, head: head_sha)
    expect(result[:check_history]).to include(truncated: true, total: 40, examined: 2)
    expect(Legion::JSON.dump(input)).to eq(before)
  end
end
