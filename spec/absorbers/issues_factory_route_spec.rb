# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/github/absorbers/helpers'
require 'legion/extensions/github/absorbers/issues'

module Legion
  unless defined?(Runner)
    module Runner
      module Status
        def self.generate_task_id(**)
          { success: true, task_id: 1 }
        end
      end
    end
  end
end

RSpec.describe Legion::Extensions::Github::Absorbers::Issues do
  let(:payload) do
    {
      'action'     => 'opened',
      'issue'      => {
        'number' => 42, 'title' => 'Fix sandbox timeout', 'body' => 'Add timeout configuration.'
      },
      'repository' => {
        'name' => 'lex-exec', 'owner' => { 'login' => 'LegionIO' }, 'default_branch' => 'main'
      }
    }
  end
  let(:task_message) { double('task message', publish: true) }

  before do
    allow(Legion::Cache).to receive(:set)
    allow(Legion::Settings).to receive(:dig) do |*keys|
      case keys
      when %i[transport connected] then true
      when %i[fleet work_item engine] then 'factory'
      end
    end
    allow(Legion::Runner::Status).to receive(:generate_task_id).and_return(success: true, task_id: 99)
    allow(Legion::Transport::Messages::Task).to receive(:new).and_return(task_message)
  end

  it 'creates a task and publishes it to the factory pipeline route' do
    expect(Legion::Runner::Status).to receive(:generate_task_id).with(
      runner_class: 'Legion::Extensions::Factory::Runners::Factory', function: 'run_pipeline',
      payload: hash_including(source: 'github', title: 'Fix sandbox timeout')
    )
    expect(Legion::Transport::Messages::Task).to receive(:new).with(
      hash_including(
        work_item: hash_including(source: 'github', title: 'Fix sandbox timeout'),
        function: 'run_pipeline', task_id: 99, master_id: 99,
        routing_key: 'lex.factory.runners.factory.run_pipeline',
        exchange: 'lex.factory'
      )
    ).and_return(task_message)
    expect(task_message).to receive(:publish)

    result = described_class.absorb(payload: payload)

    expect(result[:absorbed]).to be(true)
    expect(result[:work_item_id]).to be_a(String)
  end

  context 'when engine is not factory (default assessor route)' do
    before do
      allow(Legion::Settings).to receive(:dig) do |*keys|
        case keys
        when %i[transport connected] then true
        when %i[fleet work_item engine] then 'assessor'
        end
      end
    end

    it 'publishes to the assessor route without an explicit exchange' do
      captured = nil
      allow(Legion::Transport::Messages::Task).to receive(:new) do |**opts|
        captured = opts
        task_message
      end
      expect(task_message).to receive(:publish)

      result = described_class.absorb(payload: payload)

      expect(result[:absorbed]).to be(true)
      expect(captured).to include(function: 'assess', routing_key: 'lex.assessor.runners.assessor.assess')
      expect(captured).not_to have_key(:exchange)
    end
  end
end
