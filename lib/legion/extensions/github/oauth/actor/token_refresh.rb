# frozen_string_literal: true

require 'legion/extensions/github/settings'

require 'legion/crypt/helper'

module Legion
  module Extensions
    module Github
      module OAuth
        module Actor
          class TokenRefresh < Legion::Extensions::Actors::Every
            include Legion::Crypt::Helper

            def vault_namespace = 'github'

            def runner_class
              self.class
            end

            def use_runner?    = false
            def check_subtask? = false
            def generate_task? = false

            def time
              3 * 60 * 60
            end

            # Read-only settings predicate; no request, token refresh or cache I/O.
            # rubocop:disable-next Legion/Extension/ActorEnabledSideEffects
            def enabled?
              oauth_settings[:client_id] && oauth_settings[:client_secret]
            rescue NotImplementedError, ArgumentError, NameError, TypeError, FrozenError => e
              raise e
            rescue StandardError => e
              handle_exception(e, level: :warn, operation: :github_token_refresh_enabled)
              false
            end

            def manual
              settings = oauth_settings
              return unless settings[:client_id] && settings[:client_secret]

              token_entry = fetch_delegated_token
              return unless token_entry&.dig(:refresh_token)

              auth = Object.new.extend(Legion::Extensions::Github::OAuth::Runners::Auth)
              result = auth.refresh_token(
                client_id:     settings[:client_id],
                client_secret: settings[:client_secret],
                refresh_token: token_entry[:refresh_token]
              )
              return unless result.dig(:result, 'access_token')

              store_delegated_token(result[:result])
              log.info('OAuth::Actor::TokenRefresh: delegated token refreshed')
            rescue NotImplementedError, ArgumentError, NameError, TypeError, FrozenError => e
              raise e
            rescue StandardError => e
              handle_exception(e, level: :warn, operation: :github_token_refresh_manual)
            end

            def oauth_settings
              Legion::Settings[:github][:oauth]
            end

            def fetch_delegated_token
              vault_get('oauth/delegated/token')
            rescue NotImplementedError, ArgumentError, NameError, TypeError, FrozenError => e
              raise e
            rescue StandardError => e
              handle_exception(e, level: :warn, operation: :github_token_refresh_fetch_delegated_token)
              nil
            end

            def store_delegated_token(token_data)
              vault_write('oauth/delegated/token', **token_data)
            rescue NotImplementedError, ArgumentError, NameError, TypeError, FrozenError => e
              raise e
            rescue StandardError => e
              handle_exception(e, level: :warn, operation: :github_token_refresh_store_delegated_token)
            end
          end
        end
      end
    end
  end
end
