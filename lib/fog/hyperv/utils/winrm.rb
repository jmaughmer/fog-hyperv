# frozen_string_literal: true

require 'fog/json'
require 'fog/hyperv/utils/ps_quote'

# rubocop:disable Metrics/ModuleLength

# WinRM helper methods
module Fog::Hyperv::Utils::Winrm
  # Struct emulating a WinRM shell return
  LocalExecOutput = Struct.new(:stdout, :stderr, :exitcode)

  # The settings every command runs under: no confirmation questions, abort early
  # on errors, and no progress rendering. A cmdlet that renders a progress bar
  # (Get-FileHash, Invoke-WebRequest, Copy-Item of anything large) writes that
  # rendering into the response when it is run over a shell rather than a console,
  # and the control characters in it make the reply impossible to parse: the call
  # comes back as a WinRM transport error quoting an illegal character, with none
  # of the streams and no exit code to read. Nothing asked of Hyper-V over WinRM
  # has a use for a progress bar.
  SHELL_SETTINGS = [
    "$ConfirmPreference = 'None'",
    "$ErrorActionPreference = 'Stop'",
    '$PSNativeCommandUseErrorActionPreference = $true',
    "$ProgressPreference = 'SilentlyContinue'"
  ].join('; ').freeze

  # PowerShell renders the warning, verbose, debug and information streams onto
  # the shell's stdout, and run_cmdlist reads stdout as the JSON payload. That
  # is not theoretical: measured on a live cluster, Add-ClusterVirtualMachineRole
  # SUCCEEDED — group created, VM intact — and fog raised DecodeError quoting
  # 'Warning:' at line 1, because the cmdlet's remote-execution advisory printed
  # before the payload; Stop-ClusterNode rendered roughly 29 such lines in one
  # call. Windows PowerShell 5.1 cannot merge those streams into stderr —
  # measured on the lab node, `cmd 3>&2` is a parse error ("The '3>&2' operator
  # is reserved for future use", and the parse failure itself then exits 0, so
  # it would have silently emptied every reply). What 5.1 does take is merging
  # each stream into the success stream, so these redirects ride the rendered
  # cmdlet call together with the ADVISORY_ROUTER below, which pulls the
  # records back out. The success stream is deliberately absent from the
  # merges — the payload must stay where it is.
  STREAM_REDIRECTS = ' 3>&1 4>&1 5>&1 6>&1'

  # The router the merged advisories land in front of. Warning/verbose/debug/
  # information records are identified by their exact types (all four measured
  # on the lab node under n>&1) and handed to the host's error-line channel —
  # $Host.UI.WriteErrorLine was measured to arrive on the WinRM stderr an
  # operator reads, without producing an error record: it leaves $? true and
  # adds no FullyQualifiedErrorId, so fog's own error detection cannot mistake
  # an advisory for a failure. Everything else passes through untouched, and
  # when no advisory fires the router is invisible. The console-style TYPE:
  # prefix keeps each line as readable as the bare stdout render was.
  ADVISORY_ROUTER_HEAD = 'ForEach-Object { if ($_ -is [System.Management.Automation.WarningRecord] ' \
                         '-or $_ -is [System.Management.Automation.VerboseRecord] ' \
                         '-or $_ -is [System.Management.Automation.DebugRecord]'

  ADVISORY_ROUTER_TAIL = ') ' \
                         "{ $Host.UI.WriteErrorLine($_.GetType().Name.Replace('Record', '').ToUpper() + ': ' + $_.ToString()) } " \
                         'else { $_ } }'

  ADVISORY_ROUTER = "#{ADVISORY_ROUTER_HEAD} -or $_ -is " \
                    '[System.Management.Automation.InformationRecord]' \
                    "#{ADVISORY_ROUTER_TAIL}".freeze

  # The source shapes the merge and router may follow: a verb-noun cmdlet
  # name, and the one-variable pipe the cluster and drive requests ride —
  # '$Cluster | Get-ClusterNode', '$VM | Set-VM', '$DVD | Set-VMDvdDrive'.
  # The redirect that rides the rendered call binds to the LAST command of
  # the pipe, which is exactly the cmdlet that writes the advisories. An
  # expression ('$PSVersionTable.PSVersion' starts with a dollar but pipes
  # nowhere) and every multi-statement raw script match nothing here and are
  # left exactly as they were — claiming to clean those would be a false
  # advertisement.
  CMDLET_SOURCE = /\A(?:\$[A-Za-z_][A-Za-z0-9_]*\s*\|\s*)?[A-Z][A-Za-z0-9]*-[A-Za-z0-9-]*\z/

  # Check if the PowerShell version is newer than the value specified
  # @param version [String] a semver version to check if powershell matches
  # @returns [Boolean] is the running PowerShell newer than the given version
  # Whether THIS machine runs at least the requested PowerShell version. The
  # comparison shipped backwards — requested first — so a 5.1 host answered
  # false for 5 and a 6.x host answered true for 4.
  def ps_version?(version)
    Gem::Version.new("#{ps_version[:major]}.#{ps_version[:minor]}") >= Gem::Version.new(version)
  end

  # Run a command on the Hyper-V system
  # @param cmd [String] the PowerShell command to execute
  # @param _skip_json [Boolean] should the return data be returned as-is, instead of being sent as JSON
  # @param _target_computer [String,nil] the computer to execute the command on, in case of clustering
  # @param _operation_timeout [Integer,nil] a per-call WinRM operation window in
  #   seconds (FOG-35): the call then rides a dedicated connection carrying that
  #   window instead of the connection's configured one, because the window the
  #   WinRM service enforces travels in a per-connection header. Only a call that
  #   knows its own duration — today, the boot-disk pull — names one; every
  #   ordinary call leaves this nil and rides the configured connection unchanged.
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
  # @param operation_timeout [Integer,nil] a per-call operation window routing this
  #   list onto a long_operation_connection (see run_cmd's _operation_timeout);
  #   the host routing and the endpoint-set check run FIRST and unchanged, so the
  #   variant only ever replaces the connection for a host the call was already
  #   allowed to reach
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
      # The set check and routing happen in connection(); the window, when the
      # caller named one, then swaps ONLY the connection, never the host.
      conn = connection(computer)
      conn = long_operation_connection(conn, operation_timeout) if operation_timeout
      # The pscalls render BEFORE the shell is claimed: one can ask for the
      # endpoint's PowerShell version, and that probe is itself a run_cmd
      # over a reusable shell — the same mutex claimed inside the block
      # would deadlock the call against itself.
      pscalls = commands.map.with_index do |(command, args), idx|
        last = idx == commands.size - 1
        build_pscall(command, _to_json: last && !skip_json, _json_depth: json_depth, **args)
      end
      pscalls = [pscalls.join("\n")] unless separate_calls

      # The runspace belongs to the CONNECTION, not to this call: one is
      # opened, settings and all, and every later call rides it (see
      # with_reusable_shell). run is the one entry point — it runs one
      # script and answers with its streams.
      with_reusable_shell(conn) do |run|
        pscalls.each do |pscall|
          # Joining the pscall here repairs a latent flaw of separate_calls:
          # per-call pscalls are Arrays, and the first method call below used
          # to get one. The stream redirects this PR adds ride the rendered
          # cmdlet call inside the pscall (see build_pscall), not a wrap here:
          # PowerShell 5.1 only accepts a redirect on a command invocation, and
          # the session settings are session state of the reused runspace,
          # applied when it opened, which a wrap would also have broken.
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
    # The WHERE-builder is gone: its callers hand in a complete query already,
    # and the one place a host string became remote WQL text (FOG-34) went with
    # it. A caller that still passes WHERE arguments gets an error rather than
    # silently-ignored filters.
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

  # The names THIS endpoint reported for itself at connect, downcased —
  # the machine's short name and its own fully qualified name, whichever
  # arrived (see discover_host_names: the connection asked even before
  # FOG-27; FOG-27 only keeps the answer). This is the endpoint's SELF
  # report, for callers that must match a node name against "the machine
  # behind this client": matched as a node name, the URL host of an IP
  # endpoint like 10.0.0.5 reduces to its first label — '10' — and a
  # CNAME names no node at all. [] until the endpoint connection stands,
  # and [] forever for a host that will not answer for itself — the
  # caller degrades to the URL, it never fails and is never left to
  # guess. Frozen and shared: the answer belongs to the connection, not
  # to any one caller.
  #
  # @return [Array(String)] the names the endpoint answered for itself
  def local_host_names
    ensure_host_discovered!
    @local_host_names
  end

  # Release every runspace this client opened: the WinRM service caps the
  # shells one user may hold, so a process building clients in a loop (a
  # Foreman worker reloading compute resources) must hand them back.
  # Each release waits for the calls riding that runspace to finish; the
  # registry keys are snapshotted under @shells_mutex only, never held
  # across a close. Connections stay; a later call opens a fresh runspace.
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
      # The hand-written fallback that answers when the WQL query above
      # cannot. Its last line reached this fork as
      # `(Get-Item $VMMS).VersionInfo.ProductVersion"` — closing a double
      # quote it never opened, a parse error for the whole script on the
      # very fallback whose job is to answer when parsing WQL was not the
      # option. It ends its statement now.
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

    # The lazy self-report probe answers this question too; ask IT first, so
    # the version can never cost a shell of its own beside the names.
    ensure_host_discovered!
    @ps_version ||= run_cmd('$PSVersionTable.PSVersion', _ps_version: 1)
  end

  def build_pscall(command, _by_id: nil, _return_fields: nil, _always_include: [], **options)
    _ps_version = options.delete(:_ps_version) { ps_version[:major] }
    _to_json = options.delete(:_to_json) { true }
    _json_depth = options.delete(:_json_depth) { 1 }

    pipeline = []
    pipeline << "Where-Object {$_.id -eq '#{Fog::Hyperv::Utils::PsQuote.escape(_by_id.to_s)}'}" if _by_id
    # The projection rides single-quoted literals, one per field, with the
    # commas OUTSIDE them — argument-mode bare words already parsed as
    # exactly these strings, so every existing caller asks for what it
    # always asked for and only the bytes move. What cannot happen now: a
    # field value carrying one of the five literal-ending quotes closing its
    # own word mid-pipeline, or a `;` composing a second statement. PsQuote
    # is the one owner of the doubling inside the literal, same as every
    # other single-quoted site.
    if _return_fields
      fields = Fog::Hyperv.camelize([_return_fields].flatten)
                          .map { |field| Fog::Hyperv::Utils::PsQuote.quote(field.to_s) }
                          .join(',')
      pipeline << "Select #{fields}"
    end
    # -Depth is documented as the integer it now renders: to_i means no
    # arriving value, string or otherwise, can append a statement to the
    # pipeline this stage exists to contain. Every caller in the repo rides
    # the default 1, which renders byte for byte as before.
    pipeline << "ConvertTo-Json -Compress#{" -Depth #{_json_depth.to_i}" if _json_depth}" if _to_json

    invalid_opts = options.select { |k, _| k.to_s.start_with? '_' }
    Fog::Logger.debug "build_pscall given unexpected meta-arguments: #{invalid_opts.keys.join ', '}" if invalid_opts.any?

    options.reject! { |k, _| k.to_s.start_with?('_') }
    options.reject! do |k, v|
      !_always_include.include?(k) && (v.nil? || v.is_a?(FalseClass) || k.to_s.start_with?('_') || (v.is_a?(String) && v.empty?))
    end
    # The compact here used to drop the very nils the reject above had just
    # protected: _always_include said "send this key", compact said "nil never
    # ships", and the host got a cmdlet call with the caller's verb missing
    # (measured: an eject rendered without any Path answered the drive still
    # mounted). Only nils _always_include did not claim are droppable now; a
    # claimed nil reaches the JSON parameter round-trip Powershell.build_call
    # renders through, where ConvertFrom-Json materialises it as a $null-valued
    # hashtable entry and the @Args splat binds it as the -Name $null the caller
    # asked for.
    options = Fog::Hyperv.camelize(options.reject { |k, v| v.nil? && !_always_include.include?(k) })

    command += ' @Args' unless command.include? '@Args'
    # The merge and the router ride the rendered cmdlet call itself and go on
    # ahead of the rest of the pipeline, so the advisories the cmdlet writes are
    # pulled out of the stream before Where/Select/ConvertTo-Json ever see
    # them, and stdout carries only the payload. An expression like
    # $PSVersionTable.PSVersion, and a raw script, match nothing here and
    # render exactly as they used to. The floor is PowerShell 5.1 (Windows
    # Server 2016+): the PS 4 gate this fork carried for Server 2012 R2 went
    # with that OS leaving support — on a PS 4 host the 6>&1 is a silent
    # parse error, the exact failure mode this fork measured, and pretending
    # otherwise would re-open it for every caller.
    if CMDLET_SOURCE.match?(command.sub(/ @Args\z/, ''))
      command += STREAM_REDIRECTS
      pipeline.unshift(ADVISORY_ROUTER)
    end
    pipeline = [command] + pipeline
    Fog::Hyperv::Utils::Powershell.build_call(pipeline.join(' | '), options, _ps_version: _ps_version)
  end

  # True when a dotless name addresses the machine a registered host is on:
  # either it is that host exactly, or it is the host's FIRST LABEL. The label
  # rule is what the scan always meant — hyperv is how someone types
  # hyperv.lab.example — and it is deliberately not start_with?: under plain
  # prefix matching the name local routes to the localhost sentinel and hyp
  # routes to the endpoint, which are not node addresses. The sentinels are
  # excluded from the label rung entirely: localhost is a name only its own
  # machine answers to, and a first-label rule over it would admit
  # localhost.evil.example on a label match.
  def host_matches?(wanted, registered_host)
    return true if registered_host == wanted

    return false if %w[. localhost].include?(registered_host) || wanted.include?('.')

    registered_host.split('.').first == wanted
  end

  # True only when the machine behind a name is known to answer on it: the
  # endpoint this instance was configured with, the sentinels that mean it, one
  # of the aliases connect() registered for it, or a short name addressing a
  # node under a registered host. The comparison is exact for anything with a
  # dot in it and case-insensitive throughout; a dotless name matches a
  # registered host only as its first label.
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

  # The door that widens the endpoint set without opening it to the network:
  # for a client whose endpoint says it heads a failover cluster, the cluster's
  # own member list, read once from the already-authorized endpoint. A name the
  # door does not claim stays refused: the set still answers SSRF with a no,
  # and what the door admits is exactly the peer list a Cluster#hosts call
  # walks anyway.
  def allowed_cluster_member?(wanted)
    return false unless supports_clusters?

    # A nil answer (the read failed) is not memoized: @cluster_node_names
    # only ever holds a SUCCESSFUL read, so a transient failure is retried
    # by the next lookup instead of licensing refusals for the client's
    # whole life. An empty successful list IS memoized and never re-asked.
    names = @cluster_node_names ||= discover_cluster_node_names
    Array(names).any? do |node|
      host_matches?(wanted, node) || (!endpoint_domain.nil? && host_matches?(wanted, "#{node}.#{endpoint_domain}"))
    end
  end

  # The domain suffix the configured endpoint itself carries — the one
  # suffix under which a node's short name may be spelled out. An IP or
  # unqualified endpoint answers nil: no domain is claimed, so none is
  # trusted.
  def endpoint_domain
    host = URI.parse(@hyperv_endpoint.to_s).host.to_s
    host.include?('.') ? host.split('.', 2).last : nil
  rescue URI::Error
    nil
  end

  # The cluster's node names, read from the endpoint. The question rides the
  # already-authorized endpoint unnamed (any node answers the same list), so
  # admitting the PEERS does not widen the dial for the QUESTION. A failed
  # read answers nil — the caller memoizes only a real answer, so a transient
  # transport failure costs this lookup, not the client's whole life; the
  # next lookup asks again.
  def discover_cluster_node_names
    nodes = run_cmd('Get-ClusterNode', _return_fields: %i[name])
    Array(nodes).map { |node| node[:name].to_s.strip.downcase }.reject(&:empty?)
  rescue StandardError => e
    Fog::Logger.debug "cluster node admission read failed: #{e.message}"
    nil
  end

  # A name with a shell metacharacter in it is refused wherever it is read, even
  # when it would be refused a moment later anyway: the refusal must not depend
  # on which endpoint happens to prefix-match. The rule is HostInput's — the
  # very one the builder validator uses for the options that compose an
  # endpoint — so no value is a legal host at one door and a payload at the
  # other, and a probe of HostInput.valid_host_input? is a probe of both.
  # The refusal for a name this instance may never speak to. The message quotes
  # only the asked-for name — never any text that came back from a machine, and
  # not the configured names either, which are this instance's own business.
  # The name goes through String#inspect: a value carrying a newline could
  # otherwise forge extra lines wherever this error is logged. The text rides
  # in stderr because that is where PSError reads its message from, and the
  # exit code is the 1 a cmdlet that refuses its argument answers with.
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
    # A named target may be the endpoint answering under a name the URL does
    # not show, so the endpoint's lazy self-report must stand before the set
    # check can be complete. The probe speaks only the configured endpoint
    # with a fixed script — it carries none of the caller's data, so nothing
    # is dialed that the configured set has not already authorized.
    ensure_host_discovered! unless host.nil? || host.to_s.strip.empty? || %w[. localhost].include?(host.to_s.strip)

    # The set check is the first statement that reads the name. Every value
    # that reaches this method comes from a caller that can carry
    # user-controlled data — the target computer of a command, or the
    # computer_name a lazy load carries — and nothing below the check may run
    # for a name outside the configured set: not the scan, not the
    # composition, not endpoint_for.
    if host.nil? || host.to_s.strip.empty?
      # A bare call is the documented "configured endpoint" call (a command
      # with no target computer); it carries no name to check.
      host = '.'
    elsif !%w[. localhost].include?(host.to_s.strip) &&
          (!Fog::Hyperv::Utils::HostInput.valid_host_input?(host) || !endpoint_in_endpoint_set?(host))
      refuse_unknown_host!(host)
    end

    # The cache scan, on the same matching rule as the set check above: a name
    # that passed the check finds its connection here by exactly the same
    # comparisons, so nothing routes through a looser second door.
    existing = @connections.find do |c_host, c_connection|
      host_matches?(host.downcase, c_host.to_s.downcase) ||
        host_matches?(host.downcase, URI(connection_endpoint(c_connection).to_s).host.to_s.downcase)
    end

    if existing
      # The cache stores the connection, never the [key, connection] pair that
      # find returns: a pair stored under a short name was read back by the
      # next scan as if it were a connection, and the method call it answered
      # with was made against an Array.
      @connections[host] = existing.last unless @connections.key? host
      return existing.last
    end

    if %w[. localhost].include? host
      endpoint = @hyperv_endpoint
    else
      # FOG-9 removed the remote GetHostByName completion that used to sit
      # here. It was the one place a host string became remote PowerShell
      # text, and it answered unqualified names with a silently-composed
      # plain http endpoint. No name is completed on a machine's say-so
      # anymore: what passed the set check above goes forward verbatim, and
      # the only FQDN-ization left is Ruby's own resolver on this side of the
      # wire. One composition is refused outright: an unqualified name on a
      # TLS endpoint, because a certificate subject and a Kerberos service
      # principal are host-qualified — the same refusal the builder makes of
      # a configured endpoint that names a machine that way.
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
      # The pair-store rule again: the value stored is the connection itself,
      # so the next scan reads back what it expects.
      @connections[host] = existing.last unless @connections.key? host
      return existing.last
    end

    connect(endpoint)
  end

  # Builds the WinRM endpoint another machine answers on: the configured endpoint's
  # scheme, port and path with its host replaced by this one.
  #
  # Only hosts that passed connection()'s endpoint-set check reach this as a dial
  # target; the derivation itself — and the pair it produces, once connected — is
  # what makes a cluster that runs WinRM over HTTPS on 5986 manageable at all:
  # assuming http on 5985 would send a plain request to a port nothing is
  # listening on there.
  #
  # @param host [String] the machine to point the endpoint at
  # @return [String] a WinRM endpoint for that machine
  def endpoint_for(host)
    return "http://#{host}:5985/wsman" if @hyperv_endpoint.nil?

    configured = URI.parse(@hyperv_endpoint)
    # URI#port answers the scheme's default when the configured endpoint left it out,
    # which is the port any other WinRM listener answers on too; the scheme and the
    # path (/wsman for every listener) carry over as they were.
    "#{configured.scheme}://#{host}:#{configured.port}#{configured.path}"
  end

  # Builds the options WinRM::Connection is created with.
  #
  # Everything that only means something to a TLS listener - the verification
  # override, the trust store, the client certificate - is left out of a plain
  # http endpoint's options, where nothing on the other end could honour it.
  # Peer verification is on by default: an https endpoint without it encrypts
  # the conversation but never says who is at the other end, which over a
  # routed path is encryption that buys nothing. ruby-winrm only acts on
  # :no_ssl_peer_verification, so leaving it absent is how verification stays on.
  def winrm_connection_opts(endpoint)
    opts = {
      endpoint: endpoint,
      transport: @hyperv_transport,
      user: @hyperv_username,
      password: @hyperv_password,
      realm: @hyperv_realm
    }

    # The Kerberos service principal is built from this as "<service>/<host>@<realm>",
    # and the gem refuses a kerberos connection that names no service at all — so a
    # realm alone, which is all the Kerberos option has ever carried, could never
    # authenticate. WinRM listeners answer to WSMAN; hyperv_service covers the rare
    # listener published under a different principal.
    opts[:service] = @hyperv_service || 'WSMAN' if @hyperv_transport == :kerberos

    if URI.parse(endpoint).scheme.to_s.casecmp('https').zero?
      opts[:no_ssl_peer_verification] = true unless @hyperv_ssl_verify
      opts[:ca_trust_path] = @hyperv_ca_trust_path if @hyperv_ca_trust_path
      opts[:client_cert] = @hyperv_client_cert if @hyperv_client_cert
      opts[:client_key] = @hyperv_client_key if @hyperv_client_key
      opts[:key_pass] = @hyperv_key_pass if @hyperv_key_pass
    end

    # Absent is the gem's own default; these are only said when asked for.
    opts[:operation_timeout] = @hyperv_operation_timeout if @hyperv_operation_timeout
    opts[:receive_timeout] = @hyperv_receive_timeout if @hyperv_receive_timeout
    opts[:retry_limit] = @hyperv_retry_limit if @hyperv_retry_limit
    opts[:retry_delay] = @hyperv_retry_delay if @hyperv_retry_delay

    opts
  end

  # The names a machine answers to on the network — its own short name and the
  # fully qualified one DNS gives it — plus the PowerShell version it reports,
  # all read off the same $env:computerName in ONE single-line probe. Each
  # shell.run is a command and a receive on the wire, and the version used to
  # cost a second full shell on the first cmdlet while the names used to cost
  # one on every connect; both answers now ride the one call, which runs
  # lazily (see ensure_host_discovered!) so a client that only ever speaks WQL
  # pays no PowerShell shell at all.
  #
  # The resolution rides inside its own try: a machine whose own name
  # does not resolve answers that arm empty and STILL answers the short name.
  # One throw used to take both names down with it, and the alias the short
  # name carries is the one an IP- or CNAME-addressed endpoint needs most.
  #
  # @param fqdn [String] the host the connection was made to, to ask on
  # @return [Array(String,nil)] the short name and the resolved one, either nil
  #   when the machine reported nothing for it, the FQDN also when the machine's
  #   own name does not resolve, or both when nothing came back — a blank answer
  #   or a call that died outright
  def discover_host_names(fqdn)
    answer = run_cmd(
      '$fogShort = $env:computerName; ' \
      'try { $fogFq = [System.Net.Dns]::GetHostByName($env:computerName).Hostname } ' \
      "catch { $fogFq = '' }; " \
      '$fogShort + ";" + $fogFq + ";" + $PSVersionTable.PSVersion.Major + "." + $PSVersionTable.PSVersion.Minor',
      _target_computer: fqdn,
      _skip_json: true,
      _ps_version: 1
    ).stdout.to_s.lines.first.to_s.split(';', 4)
    short, resolved, major, minor = answer.map { |part| part.to_s.strip }
    # The version arm is only worth keeping when the machine said it in
    # numbers; a truncated or garbled answer leaves @ps_version to its own
    # dedicated probe.
    @ps_version ||= { major: major.to_i, minor: minor.to_i } if [major, minor].all? { |arm| arm.to_s.match?(/\A\d+\z/) }
    [short.to_s, resolved.to_s].map { |name| name.empty? ? nil : name.downcase }
  rescue StandardError => e
    # The resolution is contained inside the script, so a raise here is the
    # CALL dying (transport, shell), not a name that would not resolve. The
    # extra names are worth one call, not a refused connection: the connection
    # is already registered under the endpoint's own name, so a host whose
    # answer cannot be read loses the aliases and nothing else
    Fog::Logger.debug "host name discovery on #{fqdn} failed: #{e.message}"
    [nil, nil]
  end

  # The endpoint a connection was created with, read from the internal map
  # that connect() populates. Replaces instance_variable_get on the gem object.
  def connection_endpoint(conn)
    @connection_endpoints&.[](conn.object_id)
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
    (@connection_endpoints ||= {})[connection.object_id] = endpoint

    if endpoint == @hyperv_endpoint
      @connection = connection
      @connections['.'] = connection
      @connections['localhost'] = connection
    end

    # The endpoint's self-report — the names it answers to and its PowerShell
    # version — is NOT asked here: one shell on every connect left a client
    # that only speaks WQL paying for a shell it never needed. It rides the
    # first call that must name a machine (see ensure_host_discovered!).
    connection
  end

  # One WS-Man runspace costs five to six round trips — create, first
  # command, its receives, signal, delete — and opening one per call made
  # every request pay them again on a high-latency link. The client keeps
  # ONE open shell per connection; the settings are applied when it opens,
  # once, because they are session state and the session outlives the call.
  #
  # A runspace the service forgot (expired, or a dropped satellite link) is
  # not the caller's problem: the shell is reopened and THIS call replays
  # once — only while no statement has run yet, so no side effect ever runs
  # twice. A shell that dies a second time is the machine's answer.
  def with_reusable_shell(conn)
    key = conn.object_id
    mutex = shell_registry_mutex.synchronize { (@shell_mutexes ||= {})[key] ||= Mutex.new }
    mutex.synchronize do
      reopened = false
      begin
        runs = 0
        # The registry read is guarded; the open itself (a network call) runs
        # outside @shells_mutex, still under this key's mutex, so only one
        # caller ever opens a shell for a connection.
        shell = shell_registry_mutex.synchronize { (@shells ||= {})[key] }
        unless shell
          shell = open_reusable_shell(conn)
          shell_registry_mutex.synchronize { (@shells ||= {})[key] = shell }
        end
        # runs counts COMPLETED statements: a run that raises on its very
        # first call did not execute anything, so the replay stays licensed.
        # Counting before the call made the guard dead — the lost-shell
        # reopen never fired.
        #
        # The settings ride the FIRST script rather than a call of their own:
        # they are session state, so one prefixing is enough for the whole
        # runspace, and a fresh runspace costs one round trip instead of two.
        # The flag is set only after the run answered — a run that died left
        # the settings unsaid, so the replayed script carries them again.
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
        # The unlocked variant: this block already holds the key's mutex, and
        # the locking wrapper would deadlock against it.
        close_cached_shell_unlocked(key)
        retry
      end
    end
  end

  # Whether this runspace already heard its settings. Read under the registry
  # mutex; the only writer is the run lambda and the only deleter is the close.
  def shell_settings_applied?(key)
    shell_registry_mutex.synchronize { (@shell_settings_applied ||= {})[key] ? true : false }
  end

  # A fresh runspace: the settings ride the first script sent through it (see
  # with_reusable_shell), so opening is one call and no half-alive runspace
  # can be cached behind a settings round trip that itself died.
  def open_reusable_shell(conn)
    conn.shell(:powershell)
  end

  # Whether the machine said THIS shell is gone (or its link reset) rather
  # than refusing what was asked: the expired or absent runspace answers the
  # WS-Man fault 2150858843 (shell not found); the transport error and the
  # reset socket are the link dropping the session. Anything else is the
  # call's own answer — a bad command never re-runs.
  def shell_lost?(error)
    return true if error.is_a?(Errno::ECONNRESET)

    klass = error.class.name.to_s
    return true if klass.end_with?('WinRMHTTPTransportError')
    return false unless klass.end_with?('WinRMWSManFault')

    code = error.respond_to?(:code) ? error.code.to_s : ''
    code == '2150858843' || error.message.to_s.include?('2150858843')
  end

  # Release one connection's cached runspace, serialized against any call
  # riding that runspace through the key's mutex.
  def close_cached_shell(key)
    mutex = shell_registry_mutex.synchronize { (@shell_mutexes ||= {})[key] }
    if mutex
      mutex.synchronize { close_cached_shell_unlocked(key) }
    else
      close_cached_shell_unlocked(key)
    end
  end

  # Release one connection's cached runspace without touching the key's mutex:
  # for callers that already hold it (the reopen path). The settings flag goes
  # with the runspace, so a reopened one prefixes them again. Best effort: a
  # shell the service forgot answers its own close with an error, and there is
  # nothing left to clean either way. The delete is guarded; the network
  # close runs outside @shells_mutex.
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

  # Guards the @shells and @shell_mutexes registries only — never held
  # across a network shell.run or shell.close.
  def shell_registry_mutex
    @shells_mutex ||= Mutex.new
  end

  # Ask the endpoint once, lazily, for the names it answers to and its
  # PowerShell version, and register what it answers as aliases of its
  # connection. The flag is set before the dial so a machine that dies on the
  # question is asked once per client, the way connect() used to ask it once;
  # a client whose endpoint answers nothing simply keeps the URL host as its
  # only name. Callers that trigger this: connection() for any named target,
  # local_host_names, and ps_version when no earlier probe answered it.
  def ensure_host_discovered!
    return if instance_variable_defined?(:@host_names_asked)

    @host_names_asked = true
    return unless @connection

    fqdn = URI.parse(@hyperv_endpoint.to_s).host
    hostname, resolved = discover_host_names(fqdn)
    @connections[hostname] ||= @connection if hostname
    @connections[resolved] ||= @connection if resolved
    @local_hostname = hostname
    # Keep the discovery ANSWER, not only its side effects: this is the
    # endpoint's own report of which machine it is — short name and resolved
    # name, downcased, exactly as answered. Reassigned whole and frozen, so a
    # caller can read the list without copying it and nothing mutates what an
    # earlier reader holds.
    @local_host_names = [hostname, resolved].compact.uniq.freeze
  end

  # A connection carrying ONE wider operation window (FOG-35, whole-fork review).
  # The window the WinRM service enforces for a command travels in the
  # OperationTimeout header ruby-winrm builds from the CONNECTION's
  # operation_timeout — wsmv/header.rb shared_headers in winrm-2.3.9, merged
  # into every message builder — so a per-CALL window cannot be said on the
  # socket; it is a connection option, and the only way to give one call a
  # different window is to build that call its own connection carrying it. The
  # build is cheap: WinRM::Connection.new only normalises options (the socket
  # opens at shell()), the gem pairs a widened operation_timeout with its
  # receive_timeout itself (connection_opts.rb lifts a smaller receive to
  # operation_timeout + 10 at build time), and the variant is cached per
  # endpoint-and-window, so a long call repeated costs one build, not one per
  # call. It lives OUTSIDE the @connections host map on purpose: a variant that
  # could answer a host lookup would silently move ordinary traffic onto a
  # widened window.
  # @param base [WinRM::Connection] the connection the call was already routed
  #   through — its endpoint and credentials are the variant's, unchanged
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
