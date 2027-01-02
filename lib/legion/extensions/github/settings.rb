# frozen_string_literal: true

require 'legion/settings'

module Legion
  module Extensions
    module Github
      # Neither the scheduled source nor its installer can opt into observing
      # self-improvement work. This restriction also applies to core repositories.
      SELF_WORK = %r{(?<![a-z0-9])(?:gaia|agentic|mind[-_ ]?growth|synapse|coldstart|lex[-_](?:tick|extinction|mesh|privatecore)|
                   technical[-_ ]?(?:events|canary)|auto[-_ ]?generated|bot[-_ ]?generated)(?![a-z0-9])|
                   (?:^|\s)fleet:\s*(?:received|implementing|pr-open|escalated|attempt-\d+)\b|^fleet:\s|
                   \[(?:codex|copilot|claude)\]|^(?:trial|canary|autofix)(?:$|[-_/]|\s+work\b)}ix

      # Preserve the published standalone SDK's root github configuration keys.
      def self.sdk_default_settings(**)
        {
          credential_fallback: true, description_max_bytes: 32_768,
          app: {}, oauth: {}, webhook_poller: {},
          cache: { ttls: { repo: 600, issue: 120, pull_request: 60, commit: 86_400, branch: 120,
                           user: 3600, org: 3600, search: 60, default: 300 } },
          scope_registry: { org_ttl: 3600, repo_ttl: 300, denied_ttl: 300 }
        }
      end

      def self.default_settings(**)
        {
          runners:            { auth: { remote_invocable: false }, app: { remote_invocable: false } },
          collector_recovery: { enabled: true, grace_seconds: 600, max_age_seconds: 604_800, batch_size: 5 },
          technical_events:   {
            enabled: false, only: false, interval_seconds: 120, page_size: 8, file_pages: 4, timeout_seconds: 10, check_delay_seconds: 600,
            history_commits: 12, history_episodes: 8, refresh_every: 4, overlap_policy: 'allow_one_stale', origin_ttl_seconds: 3600,
            repositories: %w[LegionIO/LegionIO LegionIO/legion-data LegionIO/legion-transport LegionIO/legion-settings LegionIO/legion-llm],
            excluded_authors: [], excluded_changes: []
          }
        }
      end

      def self.technical_repositories(policy:, **)
        repositories = policy.fetch(:repositories)
        raise ArgumentError, 'technical_events.repositories must be an array' unless repositories.is_a?(Array)

        repositories.map do |repository|
          unless repository.is_a?(String) && repository.match?(%r{\ALegionIO/[a-z0-9][a-z0-9_.-]{0,99}\z}i) && !repository.match?(SELF_WORK)
            raise ArgumentError, 'technical_events requires an explicit, independent LegionIO repository'
          end

          name = repository.split('/').last
          "LegionIO/#{name.casecmp?('LegionIO') ? 'LegionIO' : name.downcase}"
        end.uniq
      end
    end
  end
end

Legion::Settings.merge_settings(:github, Legion::Extensions::Github.sdk_default_settings)
