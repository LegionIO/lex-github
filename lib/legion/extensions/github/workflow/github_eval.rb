# frozen_string_literal: true

require 'sequel'
require 'legion/json'
require 'legion/json/helper'
require 'legion/settings/helper'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Github
      module Workflow
        class GithubEval
          include Legion::Settings::Helper
          include Legion::Logging::Helper
          include Legion::JSON::Helper

          class Conflict < StandardError; end

          NAME = 'github.technical.eval'
          SOURCE = 'Legion::Extensions::Github::Runners::TechnicalEvents'
          TARGET = 'Legion::Extensions::Eval::Canary::Runners::Technical'
          RECOVERY_NAME = 'github.technical.eval.recovery'
          RULE_FIELDS = %i[conditions transformation engine delay options debug].freeze
          OVERLAP_POLICIES = %w[forbid allow_one_stale].freeze

          def initialize(mode:, dry_run: false, limit: nil, **)
            raise ArgumentError, 'Invalid GitHub evaluation operation' unless %i[status history enable disable].include?(mode)
            raise Conflict, 'Use --limit only with --history' if !limit.nil? && mode != :history
            raise Conflict, '--limit must be a positive integer' unless limit.nil? || (limit.is_a?(Integer) && limit.positive?)

            @mode = mode
            @dry_run = dry_run
            @limit = limit
          end

          def segments = [:github]

          def call(expected_revision: nil, chain_id: nil, relationship_ids: [], **)
            @observer_route = nil
            dependencies
            prepare_scope(expected_revision: expected_revision, chain_id: chain_id, relationship_ids: relationship_ids)
            resolve_endpoints
            @link = existing_link
            @chain_id = chain_id || @link&.[](:chain_id)
            @graph = @chain_id && @loader.status(NAME, chain_id: @chain_id)
            raise Conflict, "Cannot inspect the selected graph (#{@graph[:error]})" if @graph && !@graph[:success]

            @rows = existing_schedules
            return inspection if %i[status history].include?(@mode)

            configure_feed if @mode == :enable
            raise Conflict, 'Activation prerequisite: coordinated source submission and consumer readiness are unverified' if @mode == :enable && !@dry_run

            reconcile
          rescue Sequel::Error => e
            handle_exception(e, level: :warn, operation: :github_eval)
            raise Conflict, 'Check the registered workflow schema and shared Data binding', cause: nil
          end

          private

          def prepare_scope(expected_revision:, chain_id:, relationship_ids:, **)
            @tenant = Legion::Settings[:data][:tenant_id]
            raise Conflict, 'Use a nonempty data.tenant_id or leave it unset' unless @tenant.nil? || (@tenant.is_a?(String) && !@tenant.strip.empty?)
            unless (chain_id.nil? || (chain_id.is_a?(Integer) && chain_id.positive?)) && relationship_ids.is_a?(Array) &&
                   relationship_ids.all? { |id| id.is_a?(Integer) && id.positive? } && relationship_ids.uniq == relationship_ids
              raise Conflict, 'Use explicit positive graph identities'
            end

            @expected_revision = expected_revision
            @selected_ids = relationship_ids
          end

          def dependencies
            gem 'lex-scheduler', '>= 0.4.7'
            require 'legion/extensions/scheduler/client'
            require 'legion/extensions/scheduler/data/models/schedule'
            require 'legion/extensions/scheduler/data/models/schedule_occurrence'
            require 'legion/workflow/manifest'
            require 'legion/workflow/loader'
            @schedules = Legion::Extensions::Scheduler::Data::Model::Schedule
            @scheduler = Legion::Extensions::Scheduler::Client.new
            @loader = Legion::Workflow::Loader.new
            # Optional Host APIs introduced after 1.9.52; the SDK has no Host runtime dependency.
            unless @loader.respond_to?(:preview) && @loader.respond_to?(:withdraw) && @scheduler.respond_to?(:reconcile_schedule)
              raise Conflict, 'Native workflow preview and schedule reconciliation are required'
            end

            verify_migrations
          rescue LoadError => e
            handle_exception(e, level: :warn, operation: :github_eval_dependencies)
            raise Conflict, 'Install compatible native workflow and Scheduler support', cause: nil
          end

          def verify_migrations
            required = {
              Legion::Data::Model::Relationship                              => %i[chain_id trigger_id action_id options active relationship_type],
              Legion::Data::Model::Task                                      => %i[tenant_id function_args results payload parent_id relationship_id],
              @schedules                                                     => %i[context lock_version definition_version interval_basis overlap_policy
                                                                                   misfire_policy],
              Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence => %i[schedule_id task_id occurrence_key completed_at]
            }
            required.each do |model, fields|
              Legion::Data::Models.validate_shared_binding!(model: model)
              raise Conflict, "Check #{model.table_name} migrations before inspecting the feed" unless (fields - model.columns).empty?
            end
          end

          def resolve_endpoints
            @source = function_id(extension: 'github', namespace: SOURCE, function: 'collect', prefix: 'lex.github.runners.technical_events')
            @target = function_id(extension: 'eval_canary', namespace: TARGET, function: 'evaluate_change', prefix: 'lex.eval.canary.runners.technical')
          end

          def function_id(extension:, namespace:, function:, prefix:)
            runners = Legion::Data::Model::Runner.where(namespace: namespace).limit(2).all
            raise Conflict, "Expected one registered runner for #{namespace}##{function}" unless runners.one?

            runner = runners.first
            owner = runner.extension
            functions = runner.functions_dataset.where(name: function).limit(2).all
            unless owner && owner[:name] == extension && owner[:namespace] == namespace.partition('::Runners::').first && functions.one?
              raise Conflict, "Expected one registered function and owner for #{namespace}##{function}"
            end

            entry = functions.first
            records = [owner, runner, entry]
            raise Conflict, "Different tenant for #{namespace}##{function}" if records.any? { |row| row[:tenant_id] && row[:tenant_id] != @tenant }

            unless @mode == :disable
              raise Conflict, "Inactive registration for #{namespace}##{function}" unless records.all? { |row| row[:active] }
              unless entry[:remote_invocable] && runner[:routing_key] == prefix && owner[:exchange] == prefix.partition('.runners.').first
                raise Conflict, "Expected a registered subscription for #{namespace}##{function}"
              end
            end
            entry.id
          end

          def existing_link
            rows = Legion::Data::Model::Relationship.where(name: NAME).or(trigger_id: @source, action_id: @target).limit(2).all
            return if rows.empty? && @selected_ids.empty?
            raise Conflict, 'A different or duplicate relationship owns the GitHub evaluation name or endpoints' unless selected_link?(rows: rows)

            row = rows.first
            legacy_status = row[:relationship_type] != 'technical_canary' || row[:status] == (row[:active] ? 'active' : 'inactive')
            unless %w[technical_canary chain].include?(row[:relationship_type]) && legacy_status
              raise Conflict, 'Unsupported GitHub evaluation relationship rules remain held'
            end

            scope = row[:options].nil? ? {} : decoded(value: row[:options])
            raise Conflict, 'Unsupported relationship options remain held' unless scope.is_a?(Hash)
            raise Conflict, 'Different relationship tenant' if scope.key?(:tenant_id) && scope[:tenant_id] != @tenant

            row
          end

          def selected_link?(rows:, **)
            rows.one? && rows.first.values.values_at(:name, :trigger_id, :action_id) == [NAME, @source, @target] &&
              (@selected_ids.empty? || @selected_ids == [rows.first.id])
          end

          def existing_schedules
            allowed = Legion::Extensions::Github.technical_repositories(policy: settings[:technical_events])
            @schedules.where(function_id: @source).or(Sequel.like(:name, "#{NAME}/%")).order(:id).each_with_object({}) do |row, index|
              repository = row[:name].to_s.delete_prefix("#{NAME}/")
              payload = decoded(value: row[:payload])
              unless !index.key?(repository) && row[:name] == "#{NAME}/#{repository}" && row[:function_id] == @source &&
                     payload == { repository: repository } && allowed.include?(repository) && OVERLAP_POLICIES.include?(row[:overlap_policy])
                raise Conflict, "Conflicting or duplicate GitHub evaluation schedule #{row.id}"
              end

              context = decoded(value: row[:context])
              raise Conflict, "Unsupported schedule context #{row.id}" unless context.is_a?(Hash)
              raise Conflict, "Different schedule tenant #{row.id}" if context[:tenant_id] != @tenant

              index[repository] = row
            end
          end

          def configure_feed
            policy = settings[:technical_events]
            evaluation = Legion::Settings[:extensions][:eval]&.[](:canary)
            unless policy.is_a?(Hash) && policy[:enabled] == true && evaluation.is_a?(Hash) && evaluation[:enabled] == true
              raise Conflict, 'Enable the selected GitHub technical feed and Eval canary before previewing'
            end

            @interval, @overlap = policy.values_at(:interval_seconds, :overlap_policy)
            unless @interval.is_a?(Integer) && @interval.positive? && OVERLAP_POLICIES.include?(@overlap)
              raise Conflict, 'The technical feed requires a positive interval and supported overlap policy'
            end

            @repositories = Legion::Extensions::Github.technical_repositories(policy: policy)
            raise Conflict, 'Configure at least one repository' if @repositories.empty?
          rescue ArgumentError => e
            raise Conflict, e.message
          end

          def definition
            options = @link && decoded(value: @link[:options])
            relationship = (@link ? @link.values.slice(*RULE_FIELDS) : { delay: 0 }).merge(
              relationship_id: @link&.id, name: NAME, trigger: endpoint(id: @source), action: endpoint(id: @target),
              relationship_type: 'chain', allow_new_chains: false, active: false, status: 'inactive', options: options
            )
            { name: NAME, chain_id: @chain_id, tenant_id: @tenant, scope: options&.[](:scope), scope_kind: options&.[](:scope_kind),
              scope_ref: options&.[](:scope_ref), active: false, relationships: [relationship] }
          end

          def endpoint(id:)
            entry = Legion::Data::Model::Function[id]
            runner = entry.runner
            { extension: runner.extension[:name], runner: runner[:name], function: entry[:name], function_id: id }
          end

          def schedule_attributes(repository:, row:)
            context = row ? decoded(value: row[:context]) : { tenant_id: @tenant }.compact
            context = context.merge(chain_id: @chain_id) if @mode == :enable && @chain_id
            { name: "#{NAME}/#{repository}", function_id: @source, cron: row&.[](:cron),
              interval: @mode == :enable ? @interval : row[:interval], payload: { repository: repository }, context: context,
              transformation: row&.[](:transformation), task_ttl: row&.[](:task_ttl),
              interval_basis: row&.[](:interval_basis) || 'scheduled', overlap_policy: @mode == :enable ? @overlap : row[:overlap_policy],
              misfire_policy: row&.[](:misfire_policy) || 'coalesce' }
          end

          def reconcile
            manifest = Legion::Workflow::Manifest.new(definition: definition)
            preview = @loader.preview(manifest: manifest, expected_revision: @expected_revision, activate: false)
            conflicts = preview[:success] ? [] : [{ owner: :workflow, reason: preview[:error] }]
            plans, schedule_conflicts = preview_schedules
            conflicts.concat(schedule_conflicts)
            recovery = recovery_preview if @mode == :enable
            if recovery&.dig(:receipt, :success) == false
              conflicts << { owner: :scheduler, schedule_id: recovery[:schedule_id], reason: recovery[:receipt][:reason] }
            end
            if @mode == :disable && !@dry_run
              raise Conflict, 'Disable prerequisite: the legacy edge has not been converted to its native chain' if @link && !@chain_id
              raise Conflict, 'Native workflow or schedule revision conflict' unless conflicts.empty?

              return withdraw(plans: plans, preview: preview)
            end
            inspection.merge(success: conflicts.empty?, definition: definition, definition_digest: preview[:definition_digest],
                             prior_revision: preview[:prior_revision], conflicts: conflicts, schedule_previews: plans.map { |plan| plan[:receipt] },
                             recovery: recovery)
          rescue Legion::Extensions::Scheduler::InvalidSchedule => e
            handle_exception(e, level: :warn, operation: :github_eval_schedule)
            raise Conflict, "Native schedule reconciliation refused: #{e.message}", cause: nil
          end

          def preview_schedules
            conflicts = []
            plans = ((@repositories || []) | @rows.keys).sort.map do |repository|
              row = @rows[repository]
              proposed = schedule_attributes(repository: repository, row: row)
              receipt = @scheduler.reconcile_schedule(schedule_id: row&.id, definition: proposed, expected_revision: row&.[](:lock_version),
                                                      activate: false, dry_run: true)
              conflicts << { owner: :scheduler, schedule_id: row&.id, reason: receipt[:reason] } unless receipt[:success]
              { repository: repository, row: row, definition: proposed, receipt: receipt }
            end
            [plans, conflicts]
          end

          def recovery_preview
            policy = settings[:collector_recovery]
            return { enabled: false } unless policy[:enabled] == true

            function = function_id(extension: 'github', namespace: SOURCE, function: 'recover_collectors', prefix: 'lex.github.runners.technical_events')
            rows = @schedules.where(name: RECOVERY_NAME).or(function_id: function).limit(2).all
            unless rows.empty? || (rows.one? && rows.first[:name] == RECOVERY_NAME && rows.first[:function_id] == function)
              raise Conflict, 'Conflicting collector recovery schedule'
            end

            row = rows.first
            cadence = @scheduler.settings[:poll_interval_seconds]
            raise Conflict, 'The existing Scheduler poll cadence must be a positive integer' unless cadence.is_a?(Integer) && cadence.positive?

            context = row ? decoded(value: row[:context]) : { tenant_id: @tenant }.compact
            raise Conflict, 'Conflicting collector recovery scope' unless context.is_a?(Hash) && context[:tenant_id] == @tenant

            context = context.merge(chain_id: @chain_id) if @chain_id
            proposed = { name: RECOVERY_NAME, function_id: function, cron: nil, interval: cadence, payload: {}, context: context,
                         transformation: nil, task_ttl: nil, interval_basis: 'scheduled', overlap_policy: 'forbid', misfire_policy: 'coalesce' }
            receipt = @scheduler.reconcile_schedule(schedule_id: row&.id, definition: proposed, expected_revision: row&.[](:lock_version),
                                                    activate: false, dry_run: true)
            { enabled: true, activation_ready: false, schedule_id: row&.id, definition: proposed, receipt: receipt }
          end

          def withdraw(plans:, preview:)
            changed = false
            if @link && (@link[:active] || @graph[:active])
              receipt = @loader.withdraw(name: NAME, expected_revision: @expected_revision || preview[:prior_revision])
              raise Conflict, "Native graph withdrawal failed (#{receipt[:error]})" unless receipt[:success]

              changed = true
            end
            plans.each do |plan|
              row = plan[:row]
              next unless row && row[:active]

              receipt = @scheduler.reconcile_schedule(schedule_id: row.id, definition: plan[:definition], expected_revision: row[:lock_version],
                                                      activate: false, dry_run: false)
              raise Conflict, "Native schedule withdrawal failed (#{receipt[:reason]})" unless receipt[:success]

              changed ||= receipt[:changed]
            end
            @link&.refresh
            @graph = @loader.status(NAME, chain_id: @chain_id) if @chain_id
            @rows = existing_schedules
            inspection.merge(action: changed ? :disable : :unchanged, changed: changed)
          end

          def inspection
            schedules = @rows.map do |repository, row|
              entry = { repository: repository, schedule_id: row.id, active: row[:active], interval_seconds: row[:interval],
                        overlap_policy: row[:overlap_policy], action: :unchanged }
              entry.merge!(history(schedule: row)) if @mode == :history && @link
              entry
            end
            state = if !@link then :absent
                    elsif !@link[:active] || (@graph && !@graph[:active]) then :disabled
                    elsif schedules.any? { |row| row[:active] } then :enabled
                    else :unscheduled
                    end
            result = { success: true, name: NAME, action: :unchanged, changed: false, dry_run: @dry_run, status: state,
                       relationship_id: @link&.id, relationship_ids: @link ? [@link.id] : [], trigger_id: @source, action_id: @target,
                       chain_id: @chain_id, definition_digest: nil, prior_revision: @graph&.[](:revision), conflicts: [],
                       synapse_id: nil, schedules: schedules }
            result[:issue_reviews] = issue_reviews(result: result) if @mode == :history
            result[:synapse_id] = @observer_route[:synapse_id] if @observer_route
            result
          end

          def history(schedule:)
            tasks = Legion::Data::Model::Task.where(tenant_id: @tenant)
            slots = Legion::Extensions::Scheduler::Data::Model::ScheduleOccurrence.where(schedule_id: schedule.id)
            parents = tasks.where(function_id: @source, id: slots.select(:task_id))
            latest = parents.reverse_order(:id).first
            result = { poll_task_id: latest&.id, poll_status: latest&.[](:status),
                       queued_poll_ids: parents.where(status: 'task.queued').order(:id).limit(2).select_map(:id) }
            children = tasks.where(parent_id: parents.select(:id), relationship_id: @link.id, function_id: @target, cancelled_at: nil,
                                   status: %w[task.completed task.failed task.skipped])
                            .exclude(results: nil).reverse_order(:id).limit(@limit || 100)
            child = children.find { |row| matching_evaluation?(child: row, repository: schedule[:name].delete_prefix("#{NAME}/")) }
            if child
              result.merge(source_task_id: child[:parent_id], evaluation_task_id: child.id, evaluation_status: child[:status],
                           signal_id: nil, outcome: decoded(value: child[:results])[:status])
            else
              result
            end
          end

          def matching_evaluation?(child:, repository:)
            parent = Legion::Data::Model::Task.where(id: child[:parent_id], function_id: @source, tenant_id: @tenant,
                                                     status: 'task.completed', cancelled_at: nil).first
            return false unless parent

            source = decoded(value: parent[:results])
            grade = decoded(value: child[:results])
            return false unless grade && evaluation_source?(parent: parent, child: child, source: source, repository: repository)

            event = source[:events].first
            return false unless event.is_a?(Hash) && event[:repository] == repository
            return false unless %i[event_id revision].all? { |field| event[field].is_a?(String) && !event[field].empty? }

            grade.values_at(:repository, :event_id, :revision) == event.values_at(:repository, :event_id, :revision) &&
              grade.values_at(:task_id, :parent_id, :relationship_id, :status) == [child.id, parent.id, @link.id, child[:status]]
          end

          def evaluation_source?(parent:, child:, source:, repository:, **)
            return false unless source && source[:success] == true && !source[:error] && source[:repository] == repository && source[:events].is_a?(Array)
            return false unless source[:events].one? && source == decoded(value: child[:function_args])
            return false unless decoded(value: parent[:function_args])&.[](:repository) == repository
            return false if @chain_id && [parent, child].any? { |task| recorded_chain(task: task) != @chain_id }

            true
          end

          def recorded_chain(task:, **)
            payload = decoded(value: task[:payload])
            return unless payload

            options = payload[:options]
            nested = options[:chain_id] if options.is_a?(Hash)
            return if payload[:chain_id] && nested && payload[:chain_id] != nested

            payload[:chain_id] || nested
          end

          def issue_reviews(result:)
            unavailable = { available: false, reason: :issue_reviews_unavailable, reviews: [] }
            observer = Legion::Settings[:extensions][:synapse]
            selected = observer.is_a?(Hash) && observer[:enabled] == true
            return unavailable unless selected && @link && Gem.loaded_specs.key?('lex-synapse')

            require 'legion/extensions/synapse/client'
            client = Legion::Extensions::Synapse::Client.new
            return unavailable unless client.respond_to?(:relationship_status) && client.respond_to?(:issue_reviews)

            @observer_route = client.relationship_status(relationship_id: @link.id, include_disabled: true)
            return unavailable unless @observer_route[:success] && @observer_route[:enrolled]

            report = client.issue_reviews(tenant_id: @tenant, limit: @limit)
            return unavailable unless report[:success] && report[:reviews].is_a?(Array)

            { available: true, reviews: observed_reviews(report: report, result: result) }
          rescue NameError, TypeError, ArgumentError, FrozenError => e
            raise e
          rescue StandardError, LoadError => e
            handle_exception(e, level: :warn, operation: :github_eval_observation)
            unavailable
          end

          def observed_reviews(report:, result:, **)
            repositories = result[:schedules].map { |row| row[:repository] }
            report[:reviews].select do |row|
              row[:relationship_id] == @link.id && row[:synapse_id] == @observer_route[:synapse_id] && repositories.include?(row[:repository])
            end
          end

          def decoded(value:)
            return value if value.is_a?(Hash)
            return unless value.is_a?(String)

            result = json_load(value)
            result if result.is_a?(Hash)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :read_github_eval_receipt)
            nil
          end
        end
      end
    end
  end
end
