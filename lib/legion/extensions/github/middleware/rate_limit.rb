# frozen_string_literal: true

require 'faraday'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Github
      module Middleware
        class RateLimit < ::Faraday::Middleware
          include Legion::Logging::Helper

          def initialize(app, handler: nil, **)
            super(app)
            @handler = handler
          end

          def on_complete(env)
            log.debug { "operation=github_http_response method=#{env.method} status=#{env.status}" }
            if env.status >= 500
              log.error "operation=github_http_response status=#{env.status}"
            elsif env.status >= 400
              log.warn "operation=github_http_response status=#{env.status}"
            elsif %i[post put patch delete].include?(env.method)
              log.info "operation=github_http_response method=#{env.method} status=#{env.status}"
            end

            remaining = env.response_headers['x-ratelimit-remaining']
            reset = env.response_headers['x-ratelimit-reset']
            return unless remaining

            remaining_int = remaining.to_i
            return unless remaining_int.zero? || env.status == 429
            return unless @handler.respond_to?(:on_rate_limit)

            reset_at = reset ? Time.at(reset.to_i) : Time.now + 60
            @handler.on_rate_limit(
              remaining: remaining_int,
              reset_at:  reset_at,
              status:    env.status,
              url:       env.url.to_s
            )
          end
        end
      end
    end
  end
end

Faraday::Response.register_middleware(
  github_rate_limit: Legion::Extensions::Github::Middleware::RateLimit
)
