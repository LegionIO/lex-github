# frozen_string_literal: true

require 'thor'
require 'legion/cli/connection'
require 'legion/cli/output'
require 'legion/cli/error'
require 'legion/logging/helper'
require 'legion/extensions/github/workflow/github_eval'

module Legion
  module Extensions
    module Github
      module CLI
        class GithubEval < Thor
          include Legion::Logging::Helper

          def self.exit_on_failure? = true

          class_option :json, type: :boolean, default: false, desc: 'Output as JSON'
          class_option :no_color, type: :boolean, default: false, desc: 'Disable color output'
          class_option :config_dir, type: :string, desc: 'Config directory path'
          check_unknown_options! only: [:github_eval]

          desc 'github-eval', 'Inspect the configured GitHub evaluation feed or preview its native workflow'
          option :status, type: :boolean, desc: 'Inspect the relationship and schedules (default)'
          option :history, type: :boolean, desc: 'Show the last poll, matching evaluation and optional issue observations'
          option :limit, type: :numeric, desc: 'Maximum history records'
          option :enable, type: :boolean, desc: 'Request activation after native submission and consumers are ready'
          option :disable, type: :boolean, desc: 'Withdraw a converted workflow while retaining identities and history'
          option :dry_run, type: :boolean, desc: 'Preview without writing (defaults to enable)'
          def github_eval(**)
            out = Legion::CLI::Output::Formatter.new(json:  options[:json] || parent_options&.[](:json),
                                                     color: !(options[:no_color] || parent_options&.[](:no_color)))
            mode = request_mode
            directory = connection_directory
            plan = Legion::Extensions::Github::Workflow::GithubEval.new(mode: mode, dry_run: options[:dry_run] == true, limit: options[:limit])
            raise Legion::CLI::Error, 'Native shared-data CLI support is unavailable' unless Legion::CLI::Connection.respond_to?(:with_shared_data)

            Legion::CLI::Connection.config_dir = directory if directory
            Legion::CLI::Connection.log_level = 'error'
            result = Legion::CLI::Connection.with_shared_data(read_only: %i[status history].include?(mode) || options[:dry_run] == true) { plan.call }
            if out.json_mode
              out.json(result)
            else
              show_result(out: out, mode: mode, result: result)
            end
            raise SystemExit, 1 unless result[:success]

            result
          rescue Legion::CLI::Error, Legion::Extensions::Github::Workflow::GithubEval::Conflict, Sequel::Error => e
            handle_exception(e, level: :warn, operation: :github_eval_cli)
            out.error(e.message)
            raise SystemExit, 1, cause: nil
          end
          default_task :github_eval

          no_commands do
            def request_mode(**)
              modes = %i[status history enable disable].select { |name| options[name] }
              raise Legion::CLI::Error, 'Choose only one of --status, --history, --enable or --disable' if modes.size > 1
              raise Legion::CLI::Error, 'Use --dry-run only with --enable or --disable' if options[:dry_run] && (options[:status] || options[:history])

              modes.first || (options[:dry_run] ? :enable : :status)
            end

            def connection_directory(**)
              directory = options[:config_dir] || parent_options&.[](:config_dir)
              if directory && (directory.strip.empty? || !Dir.exist?(File.expand_path(directory)))
                raise Legion::CLI::Error, 'The selected config directory does not exist'
              end

              directory
            end

            def show_result(out:, mode:, result:, **)
              out.detail(result.except(:schedules, :issue_reviews))
              fields = if mode == :history
                         %i[repository poll_task_id poll_status queued_poll_ids source_task_id evaluation_task_id evaluation_status signal_id outcome]
                       else
                         %i[repository schedule_id active interval_seconds planned_interval_seconds overlap_policy planned_overlap_policy action]
                       end
              rows = result[:schedules]
              out.table(fields.map(&:to_s), rows.map { |row| row.values_at(*fields) }) unless rows.empty?
              show_issue_reviews(out: out, report: result[:issue_reviews]) if mode == :history
            end

            def show_issue_reviews(out:, report:, **)
              return out.info("Issue reviews unavailable (#{report[:reason]}).") unless report[:available]
              return out.info('No issue reviews in the current window.') if report[:reviews].empty?

              fields = %i[repository issue_number change_number status eligible_reference source_task_id task_id challenge_id challenge_outcome]
              out.table(fields.map(&:to_s), report[:reviews].map { |row| row.values_at(*fields) })
            end
          end
        end
      end
    end
  end
end
