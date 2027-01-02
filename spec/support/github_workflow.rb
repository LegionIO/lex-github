# frozen_string_literal: true

require 'support/technical_events'
require 'legion/extensions/scheduler/client'

module GithubWorkflowFixture
  def self.with_data
    TechnicalEventsFixture.with_data do
      root = File.join(Gem.loaded_specs.fetch('lex-scheduler').full_gem_path, 'lib/legion/extensions/scheduler/data')
      Legion::Data::Migration.migrate_extension(path: File.join(root, 'migrations'), namespace: 'Legion::Extensions::Scheduler', name: 'scheduler')
      require 'legion/extensions/scheduler/data/models/schedule'
      require 'legion/extensions/scheduler/data/models/schedule_occurrence'
      require 'legion/extensions/scheduler/data/models/schedule_log'
      require 'legion/extensions/scheduler/data/models/schedule_collector_recovery'
      [Legion::Extensions::Scheduler::Data::Model::Schedule, Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence,
       Legion::Extensions::Scheduler::Data::Model::ScheduleLog, Legion::Extensions::Scheduler::Data::Model::ScheduleCollectorRecovery].each do |model|
        Legion::Data::Models.bind_model(model: model)
      end
      original = Legion::Settings.loader.settings[:extensions]
      Legion::Settings.loader.settings[:extensions] = original.merge(
        github: Legion::Extensions::Github.default_settings.merge(
          technical_events: Legion::Extensions::Github.default_settings[:technical_events].merge(enabled: true)
        ), scheduler: Legion::Extensions::Scheduler.default_settings,
        eval: { canary: { enabled: true } }, synapse: { enabled: false }
      )
      begin
        yield
      ensure
        Legion::Settings.loader.settings[:extensions] = original
      end
    end
  end

  def workflow_function(extension:, namespace:, runner:, function:, **)
    owner_namespace = namespace.partition('::Runners::').first
    owner = Legion::Data::Model::Extension.where(namespace: owner_namespace).first
    owner ||= Legion::Data::Model::Extension.create(name: extension, namespace: owner_namespace)
    owner.update(active: true, exchange: "lex.#{extension.tr('_', '.')}")
    registered = Legion::Data::Model::Runner.create(extension_id: owner.id, name: runner, namespace: namespace, active: true,
                                                    routing_key: "#{owner[:exchange]}.runners.#{runner}")
    Legion::Data::Model::Function.create(runner_id: registered.id, name: function, active: true, remote_invocable: true)
  end
end
