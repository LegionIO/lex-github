# frozen_string_literal: true

require 'legion/extensions/github/cli/github_eval'
require 'open3'
require 'rbconfig'

RSpec.describe Legion::Extensions::Github::CLI::GithubEval do
  let(:result) { { success: true, status: :absent, schedules: [] } }
  let(:plan) { instance_double(Legion::Extensions::Github::Workflow::GithubEval, call: result) }

  before do
    allow(Legion::Extensions::Github::Workflow::GithubEval).to receive(:new).and_return(plan)
    allow(Legion::CLI::Connection).to receive(:with_shared_data).and_yield if Legion::CLI::Connection.respond_to?(:with_shared_data)
  end

  it 'loads the SDK independently and keeps native owner registration dormant behind the Host command' do
    script = <<~RUBY
      previous_features = $LOADED_FEATURES.dup
      require 'legion/extensions/github'
      independent = ($LOADED_FEATURES - previous_features).none? { |path| path.include?('/workflow/github_eval') || path.include?('/scheduler/') }
      require 'legion/cli'
      unless Legion::CLI.respond_to?(:register_library_commands)
        puts Legion::JSON.dump({ independent: independent, supported: false })
        exit 0
      end
      original = Legion::CLI::Workflow.instance_method(:github_eval)
      require 'legion/workflow/github_eval'
      legacy = Legion::Workflow::GithubEval.name == 'Legion::Workflow::GithubEval'
      load File.join(Gem.loaded_specs.fetch('lex-github').full_gem_path, 'lib/legion/extensions/github.rb')
      definition = [{ path: %w[workflow github-eval], command_class: Legion::Extensions::Github::CLI::GithubEval,
                      description: 'Schedule configured GitHub repositories for independent Eval checks through Tasker and Synapse' }]
      registration = Legion::CLI.register_library_commands(gem_name: 'lex-github', commands: definition)
      repeated = Legion::CLI.register_library_commands(gem_name: 'lex-github', commands: definition)
      conflict = false
      begin
        Legion::CLI.register_library_commands(gem_name: 'another-owner', commands: definition)
      rescue Legion::CLI::LibraryCommandConflict
        conflict = true
      end
      puts Legion::JSON.dump({ independent: independent, supported: true, dormant: registration[:dormant],
                                repeated: repeated == registration, retained: original == Legion::CLI::Workflow.instance_method(:github_eval),
                                conflict: conflict, legacy: legacy })
    RUBY
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', script)
    expect(status.success?).to be(true), "#{stderr}\n#{stdout}"
    report = Legion::JSON.load(stdout.lines.last)
    expect(report[:independent]).to be(true)
    expect(report).to include(dormant: include(%w[workflow github_eval]), repeated: true, retained: true, conflict: true, legacy: true) if report[:supported]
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
