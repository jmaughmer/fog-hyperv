# frozen_string_literal: true

module Fog
  module Hyperv
    module Utils
      # The endpoint's lazy self-report: the names it answers to and its
      # PowerShell version, probed once per endpoint-and-credentials and
      # shared across the clients one process builds for it.
      module WinrmIdentity
        # A machine's self-report (names, PowerShell version) is stable across one
        # process's life; consumers that build a client per web request paid the
        # probe's shell handshake on every page — a clustered form render builds
        # enough clients that the handshakes outran the 60 s proxy budget.
        # Shared per endpoint host for this long; expiry pays one fresh probe.
        HOST_IDENTITY_TTL = 3600

        # The store below is process-scoped, so every client of one endpoint-and-
        # identity shares it. The key carries a digest of the auth material: a
        # rotated password must never read the old identity, and the cap keeps a
        # long-lived process from growing the store without bound.
        HOST_IDENTITY_CACHE_MAX = 256
        HOST_IDENTITY_CACHE = {} # rubocop:disable Style/MutableConstant
        HOST_IDENTITY_MUTEX = Mutex.new

        def self.host_identity_cache
          HOST_IDENTITY_CACHE
        end

        def self.host_identity_mutex
          HOST_IDENTITY_MUTEX
        end

        def self.clear_host_identity_cache!
          HOST_IDENTITY_MUTEX.synchronize { HOST_IDENTITY_CACHE.clear }
        end

        # The names THIS endpoint reported for itself at connect, downcased, frozen and shared.
        #
        # @return [Array(String)] the names the endpoint answered for itself
        def local_host_names
          ensure_host_discovered!
          @local_host_names
        end

        private

        # The names a machine answers to plus its PowerShell version, read in one lazy probe.
        #
        # @param fqdn [String] the host the connection was made to
        # @return [Array(String,nil)] the short and resolved names
        def discover_host_names(fqdn)
          answer = run_cmd(
            '$fogShort = $env:computerName; ' \
            'try { $fogFq = [System.Net.Dns]::GetHostByName($env:computerName).Hostname } ' \
            "catch { $fogFq = '' }; " \
            '$fogShort + ";" + $fogFq + ";" + $PSVersionTable.PSVersion.Major + ";" + $PSVersionTable.PSVersion.Minor',
            _target_computer: fqdn,
            _skip_json: true,
            _ps_version: 1
          ).stdout.to_s.lines.first.to_s.split(';', 4)
          short, resolved, major, minor = answer.map { |part| part.to_s.strip }
          @ps_version ||= { major: major.to_i, minor: minor.to_i } if [major, minor].all? { |arm| arm.to_s.match?(/\A\d+\z/) }
          [short.to_s, resolved.to_s].map { |name| name.empty? ? nil : name.downcase }
        rescue StandardError => e
          Fog::Logger.debug "host name discovery on #{fqdn} failed: #{e.message}"
          [nil, nil]
        end

        # Ask the endpoint once, lazily, for its names and PowerShell version; while
        # a shared entry is fresh the client asks nothing.
        def ensure_host_discovered!
          return if instance_variable_defined?(:@host_names_asked)

          @host_names_asked = true
          return unless @connection

          fqdn = URI.parse(@hyperv_endpoint.to_s).host
          hostname, resolved = shared_host_identity(fqdn)
          @connections[hostname] ||= @connection if hostname
          @connections[resolved] ||= @connection if resolved
          @local_hostname = hostname
          @local_host_names = [hostname, resolved].compact.uniq.freeze
        end

        # The self-report shared across clients of one endpoint AND credentials. A
        # failed read is never cached; a version the probe did not answer is left
        # for the client's own fallback to ask. An endpoint that cannot be keyed
        # (blank or unparseable) bypasses the store and simply answers.
        def shared_host_identity(fqdn)
          base = endpoint_cache_key(include_auth: true)
          if base.nil?
            names = discover_host_names(fqdn)
            return names.compact.any? ? names : nil
          end

          entry = shared_endpoint_cache("identity|#{base}", Fog::Hyperv::Utils::WinrmIdentity::HOST_IDENTITY_TTL) do
            names = discover_host_names(fqdn)
            names.compact.any? ? { names: names, ps_version: @ps_version } : nil
          end
          return nil if entry.nil?

          @ps_version ||= entry[:ps_version]
          entry[:names]
        end

        # The cache identity of THIS client: scheme://host:port, plus — when asked —
        # a digest of every auth/transport ivar the connection is built from. Two
        # clients that would open different connections must never share one entry;
        # the material is digested so no secret rides a cache key.
        def endpoint_cache_key(include_auth: false)
          return nil if @hyperv_endpoint.to_s.strip.empty?

          uri = URI.parse(@hyperv_endpoint.to_s)
          return nil if uri.host.to_s.empty?

          base = "#{uri.scheme.to_s.downcase}://#{uri.host.downcase}:#{uri.port}"
          return base unless include_auth

          material = [
            @hyperv_username, @hyperv_password, @hyperv_ssl_verify, @hyperv_ca_trust_path,
            @hyperv_transport, @hyperv_realm, @hyperv_service,
            @hyperv_client_cert, @hyperv_client_key, @hyperv_key_pass
          ].join("\u0000")
          "#{base}|#{Digest::SHA256.hexdigest(material)[0, 16]}"
        rescue URI::Error
          nil
        end
      end
    end
  end
end
