# frozen_string_literal: true

require 'monitor'

module Fog
  module Hyperv
    module Utils
      # Building and handing out the WinRM connections: the admission-aware
      # connection lookup, the endpoint another machine answers on, the
      # connection options, and the wider-window variant one long operation
      # rides.
      module WinrmConnection
        # The connection a call to +host+ uses; a host that does not belong to the endpoint is refused.
        # @param operation_timeout [Integer,nil] seconds one operation may take, when not the default
        # @return [WinRM::Connection]
        def winrm_connection(host = '.', operation_timeout: nil)
          base = connection(host)
          operation_timeout ? long_operation_connection(base, operation_timeout) : base
        end

        private

        # A reentrant lock: connection() may call connect(), and discovery may
        # re-enter this module on the same client. The registry itself is only
        # touched inside this lock; blocking network work stays outside it.
        def connection_registry_mutex
          @connection_registry_mutex ||= Monitor.new
        end

        def connection(host)
          # A Monitor, not a Mutex: discovery and connect() re-enter this
          # module on the same client while the registry is being built.
          connection_registry_mutex.synchronize { connection_unlocked(host) }
        end

        def connection_unlocked(host)
          # The endpoint's lazy self-report must precede the set check.
          ensure_host_discovered! unless host.nil? || host.to_s.strip.empty? || %w[. localhost].include?(host.to_s.strip)

          if host.nil? || host.to_s.strip.empty?
            host = '.'
          elsif !%w[. localhost].include?(host.to_s.strip) &&
                (!Fog::Hyperv::Utils::HostInput.valid_host_input?(host) || !endpoint_in_endpoint_set?(host))
            refuse_unknown_host!(host)
          end

          existing = @connections.find do |c_host, c_connection|
            host_matches?(host.downcase, c_host.to_s.downcase) ||
              host_matches?(host.downcase, URI(connection_endpoint(c_connection).to_s).host.to_s.downcase)
          end

          if existing
            @connections[host] = existing.last unless @connections.key? host
            return existing.last
          end

          if %w[. localhost].include? host
            endpoint = @hyperv_endpoint
          else
            # The endpoint's own host rule — the same one validate_endpoint!
            # applies: a bracketed IPv6 literal carries its own certificate identity.
            bracketed_ip = host.start_with?('[') && host.end_with?(']')
            unless host.include?('.') || bracketed_ip
              scheme = @hyperv_endpoint.nil? ? 'http' : URI.parse(@hyperv_endpoint).scheme.to_s
              if scheme.casecmp('https').zero? && @hyperv_ssl_verify
                raise Fog::Hyperv::Errors::InvalidHostInput,
                      "connection refuses #{host.inspect} on a TLS endpoint: an unqualified name carries no " \
                      'certificate subject and no Kerberos service principal that means what it says'
              end
            end
            endpoint = endpoint_for(host)
          end

          existing = @connections.find do |_, c_connection|
            connection_endpoint(c_connection) == endpoint
          end

          if existing
            @connections[host] = existing.last unless @connections.key? host
            return existing.last
          end

          connect(endpoint)
        end

        # Builds the WinRM endpoint another machine answers on.
        def endpoint_for(host)
          configured = URI.parse(@hyperv_endpoint)
          "#{configured.scheme}://#{host}:#{configured.port}#{configured.path}"
        end

        def winrm_connection_opts(endpoint)
          opts = {
            endpoint: endpoint,
            transport: @hyperv_transport,
            user: @hyperv_username,
            password: @hyperv_password,
            realm: @hyperv_realm
          }

          # Kerberos principal is "<service>/<host>@<realm>"; default WSMAN.
          opts[:service] = @hyperv_service || 'WSMAN' if @hyperv_transport == :kerberos

          if URI.parse(endpoint).scheme.to_s.casecmp('https').zero?
            opts[:no_ssl_peer_verification] = true unless @hyperv_ssl_verify
            # A blank trust path is the system CA store: pass nothing, not an empty path.
            opts[:ca_trust_path] = @hyperv_ca_trust_path unless @hyperv_ca_trust_path.to_s.empty?
            opts[:client_cert] = @hyperv_client_cert if @hyperv_client_cert
            opts[:client_key] = @hyperv_client_key if @hyperv_client_key
            opts[:key_pass] = @hyperv_key_pass if @hyperv_key_pass
          end

          # Only set when explicitly configured; otherwise the gem's own defaults apply.
          opts[:operation_timeout] = @hyperv_operation_timeout if @hyperv_operation_timeout
          opts[:receive_timeout] = @hyperv_receive_timeout if @hyperv_receive_timeout
          opts[:retry_limit] = @hyperv_retry_limit if @hyperv_retry_limit
          opts[:retry_delay] = @hyperv_retry_delay if @hyperv_retry_delay

          opts
        end

        # The endpoint a connection was created with.
        def connection_endpoint(conn)
          connection_registry_mutex.synchronize { @connection_endpoints&.[](conn) }
        end

        def connect(endpoint = nil)
          endpoint ||= @hyperv_endpoint
          fqdn = URI.parse(endpoint).host

          opts = winrm_connection_opts(endpoint)

          Fog::Logger.debug "Creating WinRM connection with #{opts.merge password: '<REDACTED>', key_pass: '<REDACTED>'}"
          require 'winrm'

          connection = WinRM::Connection.new opts
          connection.logger.level = :error
          connection_registry_mutex.synchronize do
            @connections[fqdn] = connection
            # Identity-keyed: a recycled object_id must never hand a new connection an old endpoint.
            (@connection_endpoints ||= {}.compare_by_identity)[connection] = endpoint

            if endpoint == @hyperv_endpoint
              @connection = connection
              @connections['.'] = connection
              @connections['localhost'] = connection
            end
          end

          connection
        end

        # A connection with a longer operation timeout, one per endpoint and timeout. It must
        # stay below the receive timeout, so that one is raised to at least this timeout + 30.
        # @param base [WinRM::Connection] the connection the call already routed through
        # @param operation_timeout [Integer] the window in seconds, positive
        # @return [WinRM::Connection] the lazily-built variant
        def long_operation_connection(base, operation_timeout)
          unless operation_timeout.is_a?(Integer) && operation_timeout.positive?
            raise ArgumentError,
                  "long_operation_connection takes a positive Integer window in seconds and got #{operation_timeout.inspect}"
          end

          endpoint = connection_endpoint(base) || @hyperv_endpoint
          connection_registry_mutex.synchronize do
            @long_operation_connections ||= {}
            @long_operation_connections[[endpoint, operation_timeout]] ||= begin
              require 'winrm'
              opts = winrm_connection_opts(endpoint).merge(operation_timeout: operation_timeout)
              opts[:receive_timeout] = [opts[:receive_timeout].to_i, operation_timeout + 30].max
              Fog::Logger.debug "Creating long-operation WinRM connection with #{opts.merge password: '<REDACTED>', key_pass: '<REDACTED>'}"
              connection = WinRM::Connection.new opts
              connection.logger.level = :error
              connection
            end
          end
        end

        # Drop every long-operation variant the client built (client teardown). winrm 2.x's
        # Connection owns no closeable resource of its own: its shells ride the shell
        # registry (closed by the sweep in close), its transport is lazy — dropping the
        # map IS the clean close.
        def close_long_operation_connections
          connection_registry_mutex.synchronize { @long_operation_connections = nil }
          nil
        end
      end
    end
  end
end
