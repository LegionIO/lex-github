# frozen_string_literal: true

module Legion
  module Extensions
    module Github
      module App
        module Actor
          class WebhookPoller < Legion::Extensions::Actors::Poll
            def runner_class
              self.class
            end

            def use_runner?    = false
            def check_subtask? = false
            def generate_task? = false

            def time
              60
            end

            # Read-only settings predicate; no request, token refresh or cache I/O.
            # rubocop:disable-next Legion/Extension/ActorEnabledSideEffects
            def enabled?
              github_poll_settings[:owner] && github_poll_settings[:repo]
            rescue StandardError => e
              handle_exception(e, level: :warn, operation: :github_webhook_poller_enabled)
              false
            end

            def manual
              settings = github_poll_settings
              owner = settings[:owner]
              repo = settings[:repo]
              return unless owner && repo

              client = Legion::Extensions::Github::Client.new
              unless client.respond_to?(:list_events)
                raise ArgumentError, 'GitHub webhook poller source contract is undefined; a repository alone does not select a webhook delivery source'
              end

              result = client.list_events(owner: owner, repo: repo)
              events = result[:result]
              return unless events.is_a?(Array)

              events.each do |event|
                publish_event(event)
              end
            rescue StandardError => e
              handle_exception(e, level: :error, handled: false, operation: :github_webhook_poller_manual)
              raise e
            end

            def github_poll_settings
              return {} unless defined?(Legion::Settings)

              Legion::Settings[:github]&.dig(:webhook_poller) || {}
            rescue StandardError => e
              handle_exception(e, level: :warn, operation: :github_webhook_poller_github_poll_settings)
              {}
            end

            def publish_event(event)
              Legion::Extensions::Github::App::Transport::Messages::Event.new(event).publish
            rescue StandardError => e
              handle_exception(e, level: :error, handled: false, operation: :github_webhook_poller_publish_event)
              raise e
            end
          end
        end
      end
    end
  end
end
