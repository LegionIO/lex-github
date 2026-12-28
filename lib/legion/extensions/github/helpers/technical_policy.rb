# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json/helper'
require 'legion/extensions/github/settings'

module Legion
  module Extensions
    module Github
      module Helpers
        # A reference to a different issue is not evidence of this change's
        # origin. Check actual closing links separately, in their own repository.
        class TechnicalPolicy
          include Legion::JSON::Helper

          REFERENCE = %r{https?://github\.com/[\w.-]+/[\w.-]+/(?:issues|pull)/\d+|(?<![\w.-])[\w.-]+/[\w.-]+\#\d+}i
          GENERATED = /^(?:[\t >*#_-]|🤖)*(?:this[\t ]+(?:change|pr|issue|patch|pull[\t ]+request)[\t ]+(?:was|is)[\t ]+)?
                         (?:generated[\t ]+(?:by|with|using)|generated-by:)[\t ]+\[?
                         (?:legionio|codex|claude|copilot|github[\t ]+copilot)\b|
                        ^[\t ]*\#{1,6}[\t ]+fleet[\t ]+pipeline[\t ]+--[\t ]+draft[\t ]+pr\b/ix
          ASSISTED = /^co-authored-by:[\t ]+(?:copilot|codex|claude[\t ]+(?:code|opus|sonnet|haiku)|claude(?=[\t ]*<))\b/i
          MAX_CHANGED_PATHS = 400
          RELATIVE_PATH = %r{\A[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*\z}
          CREDENTIAL_PATH = %r{(?:\A|[._/-])(?:env|git|ssh|netrc|npmrc|pypirc|id_rsa|id_ed25519|credentials?|secrets?|passwords?|
                             tokens?|api[_-]?keys?|private[_-]?keys?|pem|p12|pfx|key)(?:[._/-]|\z)|gh[pousr]_|github_pat_|AKIA[A-Z0-9]{16}}ix

          def self.validate_limits!(policy:, **)
            size = policy.fetch(:page_size)
            pages = policy.fetch(:file_pages)
            timeout = policy.fetch(:timeout_seconds)
            delay = policy.fetch(:check_delay_seconds)
            refresh = policy.fetch(:refresh_every)
            raise ArgumentError, 'technical_events.refresh_every must be at least two' unless refresh.is_a?(Integer) && refresh >= 2

            %i[history_commits history_episodes].each do |key|
              limit = policy.fetch(key)
              raise ArgumentError, "technical_events.#{key} must be an integer in 1..100" unless limit.is_a?(Integer) && limit.between?(1, 100)
            end
            raise ArgumentError, 'technical_events.page_size must be an integer in 1..100' unless size.is_a?(Integer) && size.between?(1, 100)
            raise ArgumentError, 'technical_events.file_pages must be positive' unless pages.is_a?(Integer) && pages.positive?
            raise ArgumentError, 'technical_events.timeout_seconds must be positive' unless timeout.is_a?(Integer) && timeout.positive?
            raise ArgumentError, 'technical_events.check_delay_seconds must be nonnegative' unless delay.is_a?(Integer) && !delay.negative?
          end

          def initialize(repository:, policy:, **)
            @repository = repository
            @policy = policy
          end

          def excluded?(number:, **)
            id = "#{@repository}##{number}"
            @policy.fetch(:excluded_changes).any? { |entry| entry.casecmp?(id) }
          end

          def excluded_author?(login:, **)
            @policy.fetch(:excluded_authors).any? { |name| name.casecmp?(login) }
          end

          def self_work?(text:, **)
            text.match?(GENERATED) || text.gsub(REFERENCE, '').match?(Legion::Extensions::Github::SELF_WORK)
          end

          # Reject the whole list rather than normalizing away an unsafe name
          # or silently collapsing two observations of the same file.
          def canonical_paths(paths:, **)
            return unless paths.is_a?(Array) && paths.size.between?(1, MAX_CHANGED_PATHS)
            return unless paths.all? { |path| safe_path?(path: path) }
            return if paths.sum(&:bytesize) > 16_384

            ordered = paths.sort
            ordered if ordered.each_cons(2).none? { |left, right| left == right }
          end

          # Explicit change numbers are checked on every read. Changing an
          # unrelated number must not revoke a different repository's history.
          def stamp(**)
            authors = @policy.fetch(:excluded_authors).map(&:downcase).uniq.sort
            Digest::SHA256.hexdigest(json_dump([@repository, authors, @policy.fetch(:history_commits), @policy.fetch(:file_pages)]))
          end

          def origin(node:, **)
            status = node.fetch('body').match?(ASSISTED) ? 'unverified' : 'screened'
            { origin_status: status, origin_policy: stamp }
          end

          # Inspect only the commits returned by the existing evidence query.
          # A truncated range can establish a factual head result, never origin.
          def revision_origin(pull:, links:, **)
            commits = pull.fetch('commits')
            nodes = commits.fetch('nodes')
            messages = nodes.map { |row| row.dig('commit', 'message') }
            return if messages.any? { |text| text.is_a?(String) && self_work?(text: text) }
            return 'unverified' unless links[:truncated] == false && commits.dig('pageInfo', 'hasPreviousPage') == false
            return 'unverified' unless nodes.size == commits.fetch('totalCount') && complete?(messages: messages)

            ids = nodes.map { |row| row.dig('commit', 'oid') }
            return 'unverified' unless ids.last == pull.fetch('headRefOid') && ids.uniq.size == ids.size
            return 'unverified' unless ids.all? { |id| id.is_a?(String) && id.match?(/\A[0-9a-f]{40}\z/) }

            'screened'
          end

          private

          def safe_path?(path:)
            path.is_a?(String) && path.bytesize.between?(1, 256) && path.ascii_only? && path.match?(RELATIVE_PATH) &&
              !path.match?(%r{(?:\A|/)\.{1,2}(?:/|\z)}) && !path.match?(CREDENTIAL_PATH) && !path.match?(Legion::Extensions::Github::SELF_WORK)
          end

          def complete?(messages:)
            messages.any? && messages.all? { |text| text.is_a?(String) && !text.strip.empty? && !text.match?(ASSISTED) }
          end
        end
      end
    end
  end
end
