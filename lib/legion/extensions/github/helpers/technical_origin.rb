# frozen_string_literal: true

require 'legion/cache'
require 'legion/data/helper'
require 'legion/json/helper'
require 'legion/settings/helper'
require 'legion/extensions/github/helpers/technical_policy'

module Legion
  module Extensions
    module Github
      module Helpers
        # The normal reader inspects only the accepted event, active policy
        # and local receipt. Only an explicit recheck can contact GitHub.
        class TechnicalOrigin
          include Legion::Cache::Helper
          include Legion::Settings::Helper
          include Legion::JSON::Helper
          include Legion::Data::Helper

          def self.read(event:, tenant_id:, parent_id:, **)
            new.read(event: event, tenant_id: tenant_id, parent_id: parent_id)
          end

          def read(event:, tenant_id:, parent_id:, **)
            @policy = settings[:technical_events]
            return held(reason: 'disabled') unless @policy.is_a?(Hash) && @policy[:enabled] == true && settings[:enabled] != false
            return held(reason: 'invalid_scope') unless scoped?(parent_id: parent_id, tenant_id: tenant_id)
            return held(reason: 'invalid_event') unless identified?(event: event)

            @repository = event.fetch(:repository)
            return held(reason: 'untracked') unless Legion::Extensions::Github.technical_repositories(policy: @policy).include?(@repository)

            origin = Legion::Extensions::Github::Helpers::TechnicalPolicy.new(repository: @repository, policy: @policy)
            return held(reason: 'excluded') if excluded?(event: event, origin: origin)
            return held(reason: 'unverified') if event.key?(:origin_status) && event[:origin_status] != 'screened'
            return held(reason: 'invalid_event') if !event.key?(:origin_status) && event.key?(:origin_policy)

            @stamp = origin.stamp
            return screened(reason: 'collector') if event[:origin_status] == 'screened' && event[:origin_policy] == @stamp
            return held(reason: 'changed_policy') if event.key?(:origin_status)

            legacy(event: event, tenant_id: tenant_id, parent_id: parent_id)
          end

          def recheck(parent_id:, **)
            return held(reason: 'invalid_parent') unless parent_id.is_a?(Integer) && parent_id.positive?
            return held(reason: 'data_unavailable') unless data_connected?

            tenant = Legion::Settings.dig(:data, :tenant_id)
            event = stored(parent_id: parent_id, tenant_id: tenant)
            return held(reason: 'invalid_parent') unless event

            result = read(event: event, tenant_id: tenant, parent_id: parent_id)
            return result unless renewable?(event: event, result: result)

            require 'legion/extensions/github/helpers/technical_changes'
            Legion::Extensions::Github::Helpers::TechnicalPolicy.validate_limits!(policy: @policy)
            source = Legion::Extensions::Github::Helpers::TechnicalChanges.new(repository: @repository, policy: @policy)
            reason = source.recheck(record: event)
            return held(reason: 'changed_evidence') unless event == stored(parent_id: parent_id, tenant_id: tenant)

            # Re-read the settings after I/O. Never bind work to a different scope.
            previous = [@key, @stamp, @ttl, @evidence]
            current = read(event: event, tenant_id: tenant, parent_id: parent_id)
            return current unless renewable?(event: event, result: current)
            return held(reason: 'changed_policy') unless previous == [@key, @stamp, @ttl, @evidence]

            receipt = { policy: @stamp, evidence: @evidence, checked_at: Time.now.to_i, reason: reason }
            # Keep the timestamp briefly after eligibility expires, so a reader
            # can distinguish expired proof from an unseen revision.
            return held(reason: 'cache_unavailable') unless local_cache_set(@key, receipt, ttl: @ttl * 2)

            log.debug { "operation=check_technical_origin parent_id=#{parent_id} result=#{reason}" }
            cached
          end

          def scoped?(parent_id:, tenant_id:, **)
            (tenant_id.nil? || (tenant_id.is_a?(String) && !tenant_id.strip.empty?)) &&
              tenant_id == Legion::Settings.dig(:data, :tenant_id) && parent_id.is_a?(Integer) && parent_id.positive?
          end

          def legacy(event:, tenant_id:, parent_id:, **)
            return held(reason: 'cache_unavailable') unless local_cache_connected?

            @ttl = @policy.fetch(:origin_ttl_seconds)
            raise ArgumentError, 'technical_events.origin_ttl_seconds must be a positive integer' unless @ttl.is_a?(Integer) && @ttl.positive?

            @key = ":origin:#{digest(value: [tenant_id, parent_id])}"
            @evidence = digest(value: [tenant_id, parent_id, event, @ttl])
            cached
          end

          def renewable?(event:, result:, **)
            !event.key?(:origin_status) && %w[missing expired changed_policy changed_receipt].include?(result[:origin_reason])
          end

          def identified?(event:, **)
            return false unless event in { source: 'github', repository: String, number: Integer => number, author: String, title: String, revision: String }
            return false unless number.positive? && !event[:author].empty?

            kind = { 'open_issue' => 'issue', 'merged_pull_request' => 'pull' }[event[:kind]]
            kind && event[:source_id] == "github:#{event[:repository]}:#{kind}:#{number}" && event[:event_id] == "#{event[:source_id]}:#{event[:revision]}"
          end

          def excluded?(event:, origin:, **)
            origin.excluded_author?(login: event[:author]) || origin.self_work?(text: event[:title]) ||
              [event[:number], *event[:closes]].any? { |number| origin.excluded?(number: number) }
          end

          def stored(parent_id:, tenant_id:, **)
            task = Legion::Data::Model::Task.where(id: parent_id, tenant_id: tenant_id, status: 'task.completed', cancelled_at: nil,
                                                   parent_id: nil, relationship_id: nil).first
            return unless task && task[:results].is_a?(String) && task[:function_args].is_a?(String)
            return unless task.function&.name == 'collect' && task.function.runner.namespace == 'Legion::Extensions::Github::Runners::TechnicalEvents'

            payload = json_load(task[:results])
            return unless payload in { success: true, repository: String => repository, events: [Hash => event] }
            return if payload[:error] || event[:repository] != repository
            return unless json_load(task[:function_args]) in { repository: ^repository }

            event
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :read_technical_parent, parent_id: parent_id)
            nil
          end

          def cached
            receipt = local_cache_get(@key)
            return held(reason: 'missing') unless receipt
            return held(reason: 'invalid_receipt') unless receipt in { checked_at: Integer => at, reason: String => reason }
            return held(reason: 'changed_policy') unless receipt[:policy] == @stamp
            return held(reason: 'changed_receipt') unless receipt[:evidence] == @evidence

            age = Time.now.to_i - at
            return held(reason: 'expired') unless age.between?(0, @ttl - 1)
            return screened(reason: 'rechecked') if reason == 'screened'
            return held(reason: reason) if %w[excluded changed_revision incomplete changed_evidence].include?(reason)

            held(reason: 'invalid_receipt')
          end

          def screened(reason:, **)
            { origin_status: 'screened', origin_reason: reason }
          end

          def held(reason:, **)
            { origin_status: 'unverified', origin_reason: reason }
          end

          def digest(value:, **)
            Digest::SHA256.hexdigest(json_dump(value))
          end
        end
      end
    end
  end
end
