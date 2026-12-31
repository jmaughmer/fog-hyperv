# frozen_string_literal: true

require 'monitor'

module Fog
  module Hyperv
    module Utils
      # The endpoint's lazy self-report: the names it answers to and its
      # PowerShell version, probed once per endpoint-and-credentials and
      # shared across the clients one process builds for it.
      module WinrmIdentity
        # How long the names and the PowerShell version a host reports are kept. A clustered
        # form builds many clients, and asking each time exceeded the 60 s limit of the proxy.
        HOST_IDENTITY_TTL = 3600

        # The store below is process-scoped, so every client of one endpoint-and-
        # identity shares it. The key carries a digest of the auth material: a
        # rotated password must never read the old identity, and the cap keeps a
        # long-lived process from growing the store without bound.
        HOST_IDENTITY_CACHE_MAX = 256
        HOST_IDENTITY_CACHE = {} # rubocop:disable Style/MutableConstant
        # The cache mutex never covers a network probe. Each endpoint/credential
        # key gets its own reentrant monitor for singleflight coordination.
        HOST_IDENTITY_MUTEX = Mutex.new
        HOST_IDENTITY_LOCKS = {} # rubocop:disable Style/MutableConstant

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

        # Asks the endpoint once for its names and PowerShell version, or takes them from the shared
        # cache. A second thread waits for the answer; the probe itself comes back here through its
        # own connection and returns.
        def ensure_host_discovered!
          @host_discovery_lock.synchronize do
            return if instance_variable_defined?(:@host_names_asked)

            @host_names_asked = true
            return unless @connection

            names = shared_host_identity(URI.parse(@hyperv_endpoint.to_s).host).to_a.compact.uniq
            connection_registry_mutex.synchronize { names.each { |name| @connections[name] ||= @connection } }
            @local_host_names = names.freeze
          end
        end

        # The self-report shared across clients of one endpoint AND credentials. A
        # failed read is never cached; a version the probe did not answer is left
        # for the client's own fallback to ask. An endpoint that cannot be keyed
        # (blank or unparseable) bypasses the store and simply answers.
        def shared_host_identity(fqdn)
          base = endpoint_cache_key
          if base.nil?
            names = discover_host_names(fqdn)
            return names.compact.any? ? names : nil
          end

          entry = shared_endpoint_cache("identity|#{base}", HOST_IDENTITY_TTL) do
            names = discover_host_names(fqdn)
            names.compact.any? ? { names: names, ps_version: @ps_version } : nil
          end
          return nil if entry.nil?

          @ps_version ||= entry[:ps_version]
          entry[:names]
        end

        # A failed read (nil) is not stored. Both sides get copies, so a caller cannot change what
        # another one reads.
        def shared_endpoint_cache(key, ttl)
          lock = identity_lock(key)
          begin
            lock.synchronize do
              now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
              entry = HOST_IDENTITY_MUTEX.synchronize { HOST_IDENTITY_CACHE[key] }
              return deep_dup_cache_value(entry[:value]) if entry && entry[:at] + ttl > now

              # Only this key's callers wait here; the global cache mutex is free
              # for probes and cache operations on every other endpoint.
              value = yield
              return value if value.nil?

              store_shared_endpoint_cache(key, value, ttl)
              deep_dup_cache_value(value)
            end
          ensure
            release_identity_lock(key, lock)
          end
        end

        # Keep a lock alive while any caller holds or waits for it. This avoids
        # an unbounded lock table without allowing a new probe to slip in.
        def identity_lock(key)
          HOST_IDENTITY_MUTEX.synchronize do
            entry = HOST_IDENTITY_LOCKS[key]
            unless entry
              entry = { lock: Monitor.new, users: 0 }
              HOST_IDENTITY_LOCKS[key] = entry
            end
            entry[:users] += 1
            entry[:lock]
          end
        end

        def release_identity_lock(key, lock)
          HOST_IDENTITY_MUTEX.synchronize do
            entry = HOST_IDENTITY_LOCKS[key]
            if entry && entry[:lock].equal?(lock)
              entry[:users] -= 1
              HOST_IDENTITY_LOCKS.delete(key) if entry[:users].zero?
            end
          end
        end

        def store_shared_endpoint_cache(key, value, ttl)
          write_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          HOST_IDENTITY_MUTEX.synchronize do
            store = HOST_IDENTITY_CACHE
            store.delete_if { |_k, entry| entry[:at] + entry[:ttl] <= write_now }
            if store.size >= HOST_IDENTITY_CACHE_MAX && !store.key?(key)
              oldest_key, = store.min_by { |_k, entry| entry[:at] }
              store.delete(oldest_key)
            end
            store[key] = { value: deep_dup_cache_value(value), at: write_now, ttl: ttl }
          end
        end

        def deep_dup_cache_value(obj)
          case obj
          when Hash then obj.transform_values { |v| deep_dup_cache_value(v) }
          when Array then obj.map { |v| deep_dup_cache_value(v) }
          when String then obj.dup
          else obj
          end
        end

        # The cache identity of THIS client: scheme://host:port plus a digest
        # of every auth/transport ivar the connection is built from. Two
        # clients that would open different connections must never share one
        # entry. The digest keeps secrets out of the key.
        def endpoint_cache_key
          return nil if @hyperv_endpoint.to_s.strip.empty?

          uri = URI.parse(@hyperv_endpoint.to_s)
          return nil if uri.host.to_s.empty?

          base = "#{uri.scheme.to_s.downcase}://#{uri.host.downcase}:#{uri.port}"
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
