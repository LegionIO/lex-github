# frozen_string_literal: true

require 'legion/extensions/github/cli/github_eval'

RSpec.describe Legion::Extensions::Github::CLI::GithubEval do
  let(:result) { { success: true, status: :absent, schedules: [] } }
  let(:plan) { instance_double(Legion::Extensions::Github::Workflow::GithubEval, call: result) }

  before do
    allow(Legion::Extensions::Github::Workflow::GithubEval).to receive(:new).and_return(plan)
    allow(Legion::CLI::Connection).to receive(:with_shared_data).and_yield if Legion::CLI::Connection.respond_to?(:with_shared_data)
  end

  it 'uses native read-only status with JSON output or reports its missing shared-data interface' do
    expect(Legion::Extensions::Github::Workflow::GithubEval).to receive(:new).with(mode: :status, dry_run: false, limit: nil).and_return(plan)
    if Legion::CLI::Connection.respond_to?(:with_shared_data)
      expect(Legion::CLI::Connection).to receive(:with_shared_data).with(read_only: true).and_yield
      expect { described_class.start(['--json']) }.to output(/"status"\s*:\s*"absent"/).to_stdout
    else
      expect(plan).not_to receive(:call)
      expect { described_class.start(['--json']) }.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
    end
  end

  it 'refuses incompatible modes before opening Data or constructing a workflow' do
    expect(Legion::CLI::Connection).not_to receive(:with_shared_data) if Legion::CLI::Connection.respond_to?(:with_shared_data)
    expect(Legion::Extensions::Github::Workflow::GithubEval).not_to receive(:new)
    expect { described_class.start(%w[--status --history]) }.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
  end

  if Legion::CLI::Connection.respond_to?(:with_shared_data)
    it 'retains a failure exit for an activation prerequisite conflict' do
      allow(plan).to receive(:call).and_raise(Legion::Extensions::Github::Workflow::GithubEval::Conflict, 'Activation prerequisite is unavailable')
      expect { described_class.start(['--enable']) }.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
    end
  end
end
