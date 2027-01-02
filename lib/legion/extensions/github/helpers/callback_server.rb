# frozen_string_literal: true

require 'legion/logging/helper'

require 'socket'
require 'uri'

module Legion
  module Extensions
    module Github
      module Helpers
        class CallbackServer
          include Legion::Logging::Helper

          RESPONSE_HTML = <<~HTML
            <html><body style="font-family:sans-serif;text-align:center;padding:40px;">
            <h2>GitHub authentication complete</h2><p>You can close this window.</p></body></html>
          HTML

          attr_reader :port

          def initialize
            @server = nil
            @port = nil
            @result = nil
            @mutex = Mutex.new
            @cv = ConditionVariable.new
          end

          def start
            @server = TCPServer.new('127.0.0.1', 0)
            @port = @server.addr[1]
            # Local interactive OAuth owns one callback thread and bounded shutdown.
            @thread = Thread.new { listen } # rubocop:disable ThreadSafety/NewThread
          end

          def wait_for_callback(timeout: 120, **)
            @mutex.synchronize do
              @cv.wait(@mutex, timeout) unless @result
              @result
            end
          end

          def shutdown
            @server&.close
          rescue NotImplementedError, ArgumentError, NameError, TypeError, FrozenError => e
            raise e
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: :github_callback_server_shutdown)
            nil
          ensure
            @thread&.join(2)
            @thread&.kill
          end

          def redirect_uri
            "http://127.0.0.1:#{@port}/callback"
          end

          def listen
            # A callback server accepts requests until a callback or explicit shutdown.
            loop do
              client = @server.accept
              request_line = client.gets
              client.each_line do |line|
                break if line.strip.empty?
              end

              if request_line&.include?('/callback?')
                query = request_line.split[1].split('?', 2).last
                params = URI.decode_www_form(query).to_h

                @mutex.synchronize do
                  @result = { code: params['code'], state: params['state'] }
                  @cv.broadcast
                end
              end

              client.print "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\n\r\n#{RESPONSE_HTML}"
              client.close
              break if @result
            end
          rescue IOError => e
            handle_exception(e, level: :warn, operation: :github_callback_listen)
            nil
          rescue NotImplementedError, ArgumentError, NameError, TypeError, FrozenError => e
            raise e
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: :github_callback_server_listen)
            @mutex.synchronize do
              @result ||= { error: e.message }
              @cv.broadcast
            end
          end
        end
      end
    end
  end
end
