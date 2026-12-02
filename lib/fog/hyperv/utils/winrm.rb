# frozen_string_literal: true

# hygiene: size-exempt

require 'fog/json'
require 'fog/hyperv/utils/ps_quote'
require 'digest'

# rubocop:disable Metrics/ModuleLength

# WinRM helper methods
module Fog::Hyperv::Utils::Winrm
  # Struct emulating a WinRM shell return
  LocalExecOutput = Struct.new(:stdout, :stderr, :exitcode)

  # No confirmations, stop on error, no progress rendering (a rendered progress bar
  # puts control characters in the reply and breaks parsing).
  SHELL_SETTINGS = [
    "$ConfirmPreference = 'None'",
    "$ErrorActionPreference = 'Stop'",
    '$PSNativeCommandUseErrorActionPreference = $true',
    "$ProgressPreference = 'SilentlyContinue'"
  ].join('; ').freeze

  # PS 5.1 rejects `3>&2` as a parse error; these merge into stdout and ADVISORY_ROUTER pulls them out.
  STREAM_REDIRECTS = ' 3>&1 4>&1 5>&1 6>&1'

  # Writes merged records to stderr via $Host.UI.WriteErrorLine; others pass through.
  ADVISORY_ROUTER_HEAD = 'ForEach-Object { if ($_ -is [System.Management.Automation.WarningRecord] ' \
                         '-or $_ -is [System.Management.Automation.VerboseRecord] ' \
                         '-or $_ -is [System.Management.Automation.DebugRecord]'

  ADVISORY_ROUTER_TAIL = ') ' \
                         "{ $Host.UI.WriteErrorLine($_.GetType().Name.Replace('Record', '').ToUpper() + ': ' + $_.ToString()) } " \
                         'else { $_ } }'

  ADVISORY_ROUTER = "#{ADVISORY_ROUTER_HEAD} -or $_ -is " \
                    '[System.Management.Automation.InformationRecord]' \
                    "#{ADVISORY_ROUTER_TAIL}".freeze

  # Matches a verb-noun cmdlet or a single-variable pipe, so the redirect binds to the last command.
  CMDLET_SOURCE = /\A(?:\$[A-Za-z_][A-Za-z0-9_]*\s*\|\s*)?[A-Z][A-Za-z0-9]*-[A-Za-z0-9-]*\z/

  # Check if the installed PowerShell version is at least the given one.
  # @param version [String] a semver version to compare against
  # @return [Boolean] true when the installed PowerShell version is at least `version`
  def ps_version?(version)
    Gem::Version.new("#{ps_version[:major]}.#{ps_version[:minor]}") >= Gem::Version.new(version)
  end

  # Run a command on the Hyper-V system
  # @param cmd [String] the PowerShell command to execute
  # @param _skip_json [Boolean] should the return data be returned as-is, instead of being sent as JSON
  # @param _target_computer [String,nil] the computer to execute the command on, in case of clustering
  # @param _operation_timeout [Integer,nil] a per-call WinRM operation window in seconds
  # @param options [Hash] the options to call the command with
  # @option options [Integer] _json_depth (1) the depth to limit the JSON object to on return
  # @return [Hash] the returned object from PowerShell
  def run_cmd(cmd, _skip_json: false, _target_computer: nil, _operation_timeout: nil, **options)
    _json_depth = options.delete(:_json_depth) { 1 }

    run_cmdlist([[cmd, options.dup]],
                skip_json: _skip_json,
                json_depth: _json_depth,
                target_computer: _target_computer,
                operation_timeout: _operation_timeout)
  end

  # Run a list of commands on the Hyper-V system
  # @param commands [Array<Array(String,Hash)>] a list of commands with their arguments to run
  # @param skip_json [Boolean] should the return value be given as-is, instead of being sent as JSON
  # @param target_computer [String,nil] the computer to execute the command on, in case of clustering
  # @param separate_calls [Boolean] should the commands be run separately
  # @param operation_timeout [Integer,nil] a per-call operation window routed onto a long_operation_connection
  # @param options [Hash] additional options for the call
  # @option options [Integer] json_depth (1) the depth to limit the JSON object to on return
  def run_cmdlist(commands, skip_json: false, target_computer: nil, separate_calls: false, # rubocop:disable Metrics/ParameterLists
                  operation_timeout: nil, **options)
    target_computer = [target_computer].flatten.compact
    target_computer << '.' if target_computer.empty?

    json_depth = options.delete(:json_depth) { 1 }

    Fog::Logger.debug "run_cmdlist given unknown meta-arguments: #{options.keys.join ', '}" if options.any?

    out = nil
    target_computer.each do |computer|
      conn = connection(computer)
      conn = long_operation_connection(conn, operation_timeout) if operation_timeout
      # Build pscalls before shell claim: the version probe reuses a shell and would deadlock.
      pscalls = commands.map.with_index do |(command, args), idx|
        last = idx == commands.size - 1
        build_pscall(command, _to_json: last && !skip_json, _json_depth: json_depth, **args)
      end
      pscalls = [pscalls.join("\n")] unless separate_calls

      # One runspace per connection, reused.
      with_reusable_shell(conn) do |run|
        pscalls.each do |pscall|
          script = Array(pscall).join("\n")
          Fog::Logger.debug "PS; >>> \"#{script.split("\n").join("\n\t")}\""

          out = run.call(script)
          Fog::Logger.debug "PS; <<< OUT=[#{out.stdout.inspect}] ERR=[#{out.stderr.inspect}] EXIT=[#{out.exitcode}]"

          is_success = out.exitcode.zero? &&
                       (!out.stderr.include?('FullyQualifiedErrorId') || run.call('$?').stdout.strip.downcase == 'true')

          raise Fog::Hyperv::Errors::PSError.new(out, "When executing #{script}") unless is_success
        end
      end
    end

    return out if skip_json
    return nil if out.stdout.strip.empty?

    json = Fog::JSON.decode(out.stdout)
    Fog::Hyperv.uncamelize(json)
  end

  # Perform a WQL query against the Hyper-V system
  # @param query [String] a complete WQL query to perform
  # @param _namespace [String] the namespace to perform the call in
  # @param where [Hash] rejected: WHERE arguments are no longer supported
  # @return [Hash] the return hash from the WQL query
  def run_wql(query, _namespace: 'root/virtualization/v2', **where)
    raise ArgumentError, 'run_wql takes a complete query; WHERE arguments are not supported' if where.any?

    Fog::Logger.debug "WQL; in #{_namespace} >>> #{query}"
    data =
      if local?
        raise NotImplementedError, 'Not implemented for local connection'
        # run_cmd('Get-WmiObject', query:, namespace:, _return_fields: options.keys)
      else
        @connection.run_wql(query, "#{_namespace}/*")[:xml_fragment].first
      end
    Fog::Logger.debug "WQL; <<< #{data}"

    data
  end

  # A machine's self-report (names, PowerShell version) is stable across one
  # process's life; consumers that build a client per web request paid the
  # probe's shell handshake on every page — a clustered form render builds
  # enough clients that the handshakes outran the 60 s proxy budget.
  # Shared per endpoint host for this long; expiry pays one fresh probe.
  HOST_IDENTITY_TTL = 3600

  # The whole-cluster listing changes rarely too, and the cluster_name binding
  # reads it on every form render; a full read is shared for this long while
  # filtered reads always ride the wire.
  CLUSTER_LISTING_CACHE_TTL = 120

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

  # Releases every runspace this client opened.
  def close
    keys = shell_registry_mutex.synchronize { (@shells ||= {}).keys }
    keys.each do |key|
      mutex = shell_registry_mutex.synchronize { (@shell_mutexes ||= {})[key] }
      if mutex
        mutex.synchronize { close_cached_shell_unlocked(key) }
      else
        close_cached_shell_unlocked(key)
      end
    end
    nil
  end

  private

  def version
    @version ||= begin
      run_wql('SELECT Version FROM Win32_OperatingSystem', _namespace: 'root/cimv2')[:version]
    rescue StandardError
      # Fallback via vmms.exe when WQL cannot answer.
      run_cmd(
        <<~CMD,
          $VMMS = if ([environment]::Is64BitProcess) {
            "$($env:SystemRoot)\\System32\\vmms.exe"
          } else {
            "$($env:SystemRoot)\\Sysnative\\vmms.exe"
          }
          (Get-Item $VMMS).VersionInfo.ProductVersion
        CMD
        _skip_json: true,
        _ps_version: 1
      ).stdout.strip
    end
  end

  def ps_version
    return @ps_version if @ps_version

    ensure_host_discovered!
    @ps_version ||= run_cmd('$PSVersionTable.PSVersion', _ps_version: 1)
  end

  def build_pscall(command, _by_id: nil, _return_fields: nil, _always_include: [], **options)
    _ps_version = options.delete(:_ps_version) { ps_version[:major] }
    _to_json = options.delete(:_to_json) { true }
    _json_depth = options.delete(:_json_depth) { 1 }

    pipeline = []
    pipeline << "Where-Object {$_.id -eq '#{Fog::Hyperv::Utils::PsQuote.escape(_by_id.to_s)}'}" if _by_id
    # Fields ride single-quoted literals through PsQuote.
    if _return_fields
      fields = Fog::Hyperv.camelize([_return_fields].flatten)
                          .map { |field| Fog::Hyperv::Utils::PsQuote.quote(field.to_s) }
                          .join(',')
      pipeline << "Select #{fields}"
    end
    pipeline << "ConvertTo-Json -Compress#{" -Depth #{_json_depth.to_i}" if _json_depth}" if _to_json

    invalid_opts = options.select { |k, _| k.to_s.start_with? '_' }
    Fog::Logger.debug "build_pscall given unexpected meta-arguments: #{invalid_opts.keys.join ', '}" if invalid_opts.any?

    options.reject! { |k, _| k.to_s.start_with?('_') }
    options.reject! do |k, v|
      !_always_include.include?(k) && (v.nil? || v.is_a?(FalseClass) || k.to_s.start_with?('_') || (v.is_a?(String) && v.empty?))
    end
    # Claimed nils survive for the JSON round-trip to bind as $null.
    options = Fog::Hyperv.camelize(options.reject { |k, v| v.nil? && !_always_include.include?(k) })

    command += ' @Args' unless command.include? '@Args'
    # Redirect + router ride the cmdlet call; advisory extraction precedes the pipeline.
    if CMDLET_SOURCE.match?(command.sub(/ @Args\z/, ''))
      command += STREAM_REDIRECTS
      pipeline.unshift(ADVISORY_ROUTER)
    end
    pipeline = [command] + pipeline
    Fog::Hyperv::Utils::Powershell.build_call(pipeline.join(' | '), options, _ps_version: _ps_version)
  end

  # True when a dotless name addresses the machine a registered host is on.
  def host_matches?(wanted, registered_host)
    return true if registered_host == wanted

    return false if %w[. localhost].include?(registered_host) || wanted.include?('.')

    registered_host.split('.').first == wanted
  end

  # True only when the machine behind a name is known to answer on it.
  def endpoint_in_endpoint_set?(name)
    return false unless name.is_a?(String) && !name.strip.empty?

    wanted = name.strip.downcase
    return true if %w[. localhost].include?(wanted)

    unless @hyperv_endpoint.nil?
      endpoint_host = URI.parse(@hyperv_endpoint.to_s).host.to_s.downcase
      return true if host_matches?(wanted, endpoint_host)
    end

    @connections.each do |c_host, c_connection|
      next if c_host.nil?
      return true if host_matches?(wanted, c_host.to_s.downcase)

      pair_host = URI(connection_endpoint(c_connection).to_s).host.to_s.downcase
      next if pair_host.empty?
      return true if host_matches?(wanted, pair_host)
    end
    allowed_cluster_member?(wanted)
  rescue URI::Error
    false
  end

  # For a clustered endpoint, admits the cluster's own member list (read once).
  def allowed_cluster_member?(wanted)
    return false unless supports_clusters?

    names = @cluster_node_names ||= discover_cluster_node_names
    Array(names).any? do |node|
      host_matches?(wanted, node) || (!endpoint_domain.nil? && host_matches?(wanted, "#{node}.#{endpoint_domain}"))
    end
  end

  # The domain suffix the configured endpoint carries; nil for IP or unqualified.
  def endpoint_domain
    host = URI.parse(@hyperv_endpoint.to_s).host.to_s
    host.include?('.') ? host.split('.', 2).last : nil
  rescue URI::Error
    nil
  end

  # The cluster's node names, read from the already-authorized endpoint.
  def discover_cluster_node_names
    nodes = run_cmd('Get-ClusterNode', _return_fields: %i[name])
    Array(nodes).map { |node| node[:name].to_s.strip.downcase }.reject(&:empty?)
  rescue StandardError => e
    Fog::Logger.debug "cluster node admission read failed: #{e.message}"
    nil
  end

  # The refusal for a name this instance may never speak to.
  def refuse_unknown_host!(host)
    raise Fog::Hyperv::Errors::PSError.new(
      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(
        '',
        "Refusing to connect to #{host.inspect}: it is neither the configured endpoint, nor one " \
        'of the names registered for it, nor a node under either. A client connects only to the ' \
        'endpoint it was configured with and the names discovered for that endpoint.',
        1
      ),
      'When connecting to a host outside the configured endpoint set'
    )
  end

  def connection(host)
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
      # An unqualified name on a TLS endpoint is refused outright.
      unless host.include?('.')
        scheme = @hyperv_endpoint.nil? ? 'http' : URI.parse(@hyperv_endpoint).scheme.to_s
        if scheme.casecmp('https').zero?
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
  #
  # @param host [String] the machine to point the endpoint at
  # @return [String] a WinRM endpoint for that machine
  def endpoint_for(host)
    configured = URI.parse(@hyperv_endpoint)
    "#{configured.scheme}://#{host}:#{configured.port}#{configured.path}"
  end

  # Builds the options WinRM::Connection is created with.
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
      opts[:ca_trust_path] = @hyperv_ca_trust_path if @hyperv_ca_trust_path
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

  # The endpoint a connection was created with.
  def connection_endpoint(conn)
    @connection_endpoints&.[](conn)
  end

  def connect(endpoint = nil)
    endpoint ||= @hyperv_endpoint
    fqdn = URI.parse(endpoint).host

    opts = winrm_connection_opts(endpoint)

    Fog::Logger.debug "Creating WinRM connection with #{opts.merge password: '<REDACTED>', key_pass: '<REDACTED>'}"
    require 'winrm'

    connection = WinRM::Connection.new opts
    connection.logger.level = :error
    @connections[fqdn] = connection
    # Identity-keyed, per Lint/HashCompareByIdentity: the endpoint belongs to
    # this exact object, and a recycled object_id must never hand a new
    # connection an old endpoint.
    (@connection_endpoints ||= {}.compare_by_identity)[connection] = endpoint

    if endpoint == @hyperv_endpoint
      @connection = connection
      @connections['.'] = connection
      @connections['localhost'] = connection
    end

    connection
  end

  # Keeps ONE shell per connection, settings applied on open. Lost runspaces reopen once
  # per call as long as no statement has completed (no side effect runs twice).
  def with_reusable_shell(conn)
    key = conn.object_id
    mutex = shell_registry_mutex.synchronize { (@shell_mutexes ||= {})[key] ||= Mutex.new }
    mutex.synchronize do
      reopened = false
      begin
        runs = 0
        shell = shell_registry_mutex.synchronize { (@shells ||= {})[key] }
        unless shell
          shell = open_reusable_shell(conn)
          shell_registry_mutex.synchronize { (@shells ||= {})[key] = shell }
        end
        run = lambda do |script|
          payload = shell_settings_applied?(key) ? script : "#{SHELL_SETTINGS}\n#{script}"
          result = shell.run(payload)
          shell_registry_mutex.synchronize { (@shell_settings_applied ||= {})[key] = true }
          runs += 1
          result
        end
        yield run
      rescue StandardError => e
        raise unless runs.zero? && !reopened && shell_lost?(e)

        reopened = true
        close_cached_shell_unlocked(key)
        retry
      end
    end
  end

  # Whether this runspace already heard its settings.
  def shell_settings_applied?(key)
    shell_registry_mutex.synchronize { (@shell_settings_applied ||= {})[key] ? true : false }
  end

  # A fresh runspace; settings ride the first script sent through it.
  def open_reusable_shell(conn)
    conn.shell(:powershell)
  end

  # Whether the machine said THIS shell is gone (WS-Man fault, transport error, or reset).
  def shell_lost?(error)
    return true if error.is_a?(Errno::ECONNRESET)

    klass = error.class.name.to_s
    return true if klass.end_with?('WinRMHTTPTransportError')
    return false unless klass.end_with?('WinRMWSManFault')

    code = error.respond_to?(:code) ? error.code.to_s : ''
    code == '2150858843' || error.message.to_s.include?('2150858843')
  end

  # Release one connection's cached runspace, serialized against calls riding it.
  def close_cached_shell(key)
    mutex = shell_registry_mutex.synchronize { (@shell_mutexes ||= {})[key] }
    if mutex
      mutex.synchronize { close_cached_shell_unlocked(key) }
    else
      close_cached_shell_unlocked(key)
    end
  end

  # Release one connection's cached runspace (caller already holds the key's mutex).
  def close_cached_shell_unlocked(key)
    shell = shell_registry_mutex.synchronize do
      s = (@shells ||= {}).delete(key)
      (@shell_settings_applied ||= {}).delete(key)
      s
    end
    return unless shell

    shell.close
  rescue StandardError => e
    Fog::Logger.debug "closing a cached PowerShell shell failed: #{e.message}"
  end

  # Guards @shells and @shell_mutexes registries only — never held across network I/O.
  def shell_registry_mutex
    @shell_registry_mutex ||= Mutex.new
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

    entry = shared_endpoint_cache("identity|#{base}", Fog::Hyperv::Utils::Winrm::HOST_IDENTITY_TTL) do
      names = discover_host_names(fqdn)
      names.compact.any? ? { names: names, ps_version: @ps_version } : nil
    end
    return nil if entry.nil?

    @ps_version ||= entry[:ps_version]
    entry[:names]
  end

  # Process-scoped read-sharing: fresh answers ride the store, nil (a failed
  # read) never enters it, expiry re-asks. Entries are stored with their own
  # ttl so a write can sweep everything stale, and both the write and the
  # read hand across deep copies — one consumer mutating a cached row must
  # not rewrite the store another consumer reads.
  def shared_endpoint_cache(key, ttl)
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    hit = Fog::Hyperv::Utils::Winrm.host_identity_mutex.synchronize do
      entry = Fog::Hyperv::Utils::Winrm.host_identity_cache[key]
      entry && entry[:at] + ttl > now ? [true, deep_dup_cache_value(entry[:value])] : [false, nil]
    end
    return hit[1] if hit[0]

    value = yield
    return value if value.nil?

    store_shared_endpoint_cache(key, value, ttl)
    deep_dup_cache_value(value)
  end

  def store_shared_endpoint_cache(key, value, ttl)
    write_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Fog::Hyperv::Utils::Winrm.host_identity_mutex.synchronize do
      store = Fog::Hyperv::Utils::Winrm.host_identity_cache
      store.delete_if { |_k, entry| entry[:at] + entry[:ttl] <= write_now }
      if store.size >= Fog::Hyperv::Utils::Winrm::HOST_IDENTITY_CACHE_MAX && !store.key?(key)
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

  # A connection carrying ONE wider OperationTimeout window, cached per endpoint-and-window.
  # @param base [WinRM::Connection] the connection the call already routed through
  # @param operation_timeout [Integer] the window in seconds, positive
  # @return [WinRM::Connection] the lazily-built variant
  def long_operation_connection(base, operation_timeout)
    unless operation_timeout.is_a?(Integer) && operation_timeout.positive?
      raise ArgumentError,
            "long_operation_connection takes a positive Integer window in seconds and got #{operation_timeout.inspect}"
    end

    endpoint = connection_endpoint(base) || @hyperv_endpoint
    @long_operation_connections ||= {}
    @long_operation_connections[[endpoint, operation_timeout]] ||= begin
      require 'winrm'
      opts = winrm_connection_opts(endpoint).merge(operation_timeout: operation_timeout)
      Fog::Logger.debug "Creating long-operation WinRM connection with #{opts.merge password: '<REDACTED>', key_pass: '<REDACTED>'}"
      connection = WinRM::Connection.new opts
      connection.logger.level = :error
      connection
    end
  end
end
# rubocop:enable Metrics/ModuleLength
