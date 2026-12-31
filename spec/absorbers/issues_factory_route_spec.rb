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

  it 'resolves the Factory exchange through the native Task message before publication' do
    exchange = double('factory exchange', name: 'lex.factory')
    allow(Legion::Transport::Exchange).to receive(:new).with('lex.factory').and_return(exchange)
    allow(Legion::Transport::Messages::Task).to receive(:new).and_wrap_original do |constructor, **options|
      message = constructor.call(**options)
      destination = message.exchange
      destination = destination.new(message.publish_exchange_name) if destination.is_a?(Class)
      expect(destination.name).to eq('lex.factory')
      expect(message.routing_key).to eq('lex.factory.runners.factory.run_pipeline')
      expect(message.message).to include(work_item: hash_including(source: 'github'), function: 'run_pipeline', task_id: 99)
      allow(message).to receive(:publish).and_return(true)
      message
    end

    expect(described_class.absorb(payload: payload)).to include(absorbed: true)
  end

  it 'does not claim absorption for rejected or unconfirmed publications' do
    %i[failed unknown].each do |status|
      allow(task_message).to receive(:publish).and_return(accepted: false, status: status, error: 'unconfirmed delivery')
      expect(described_class.absorb(payload: payload)).to include(
        absorbed: false, reason: :publish_failed, publication_status: status, message: 'unconfirmed delivery'
      )
    end
  end

  it 'reports runtime publication errors through the native handler' do
    allow(task_message).to receive(:publish).and_raise(IOError, 'transport offline')
    expect(described_class.absorb(payload: payload)).to include(absorbed: false, reason: :publish_failed, message: 'transport offline')
  end

  it 'propagates publication programming errors' do
    allow(task_message).to receive(:publish).and_raise(ArgumentError, 'invalid envelope')
    expect { described_class.absorb(payload: payload) }.to raise_error(ArgumentError, 'invalid envelope')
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
