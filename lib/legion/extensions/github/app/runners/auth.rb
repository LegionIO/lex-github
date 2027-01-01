# frozen_string_literal: true

require 'jwt'
require 'openssl'
require 'legion/extensions/github/helpers/client'

module Legion
  module Extensions
    module Github
      module App
        module Runners
          module Auth
            include Legion::Extensions::Github::Helpers::Client

            def generate_jwt(app_id:, private_key:, **)
              super
            end

            def create_installation_token(jwt:, installation_id:, **)
              super
            end

            def list_installations(jwt:, per_page: 30, page: 1, **)
              super
            end

            def get_installation(jwt:, installation_id:, **)
              super
            end

            include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                        Legion::Extensions::Helpers.const_defined?(:Lex, false)
          end
        end
      end
    end
  end
end
