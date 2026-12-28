# frozen_string_literal: true

require 'fog/json'
require 'fog/hyperv/utils/ps_quote'
require 'fog/hyperv/utils/shared_cache'
require 'fog/hyperv/utils/winrm_connection'
require 'fog/hyperv/utils/winrm_identity'
require 'fog/hyperv/utils/winrm_shell'
require 'digest'

# WinRM helper methods
module Fog::Hyperv::Utils::Winrm
  include Fog::Hyperv::Utils::SharedCache
  include Fog::Hyperv::Utils::WinrmConnection
  include Fog::Hyperv::Utils::WinrmIdentity
  include Fog::Hyperv::Utils::WinrmShell

  # Struct emulating a WinRM shell return
  LocalExecOutput = Struct.new(:stdout, :stderr, :exitcode)

  # PS 5.1 rejects `3>&2` as a parse error; these merge into stdout and ADVISORY_ROUTER pulls them out.
  # PS 5.0+ is the floor — stream 6 and InformationRecord are 5.0 features — and
  # the redirects are valid on every shell this gem supports.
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

  # Bootdisk pull URLs carry a per-pull nonce; the script text that rides
  # debug logs and error payloads never carries it whole.
  def redact_script_secrets(text)
    text.to_s
        .gsub(%r{/bootdisk-pull/[0-9a-f]{32}\.iso}i, '/bootdisk-pull/[REDACTED].iso')
        .gsub(%r{(https?://)[^/\s'"@]+@}i, '\1[REDACTED]@')
  end

  module_function :redact_script_secrets

  # Reads or sends the bytes, also as JSON; -NewLocalKeyProtector carries none and stays readable.
  KEY_PROTECTOR_BYTES = /Get-VMKeyProtector|\s-KeyProtector\b|["']KeyProtector["']/i

  # What a log line or an error may show of a script or of its answer.
  def loggable(text, script)
    return '[key protector, not logged]' if script.match?(KEY_PROTECTOR_BYTES) && !text.to_s.empty?

    redact_script_secrets(text)
  end

  module_function :loggable

  # Run a command on the Hyper-V system
  # @param cmd [String] the PowerShell command to execute
  # @param _skip_json [Boolean] should the return data be returned as-is, instead of being sent as JSON
  # @param _target_computer [String,nil] the computer to execute the command on, in case of clustering
  # @param _operation_timeout [Integer,nil] a per-call WinRM operation window in seconds
  # @param _retryable [Boolean] may a lost response retry the call (false for mutating calls)
  # @param options [Hash] the options to call the command with
  # @return [Hash] the returned object from PowerShell
  def run_cmd(cmd, _skip_json: false, _target_computer: nil, _operation_timeout: nil, _retryable: true, # rubocop:disable Metrics/ParameterLists
              **options)
    run_cmdlist([[cmd, options.dup]],
                skip_json: _skip_json,
                target_computer: _target_computer,
                operation_timeout: _operation_timeout,
                retryable: _retryable)
  end

  # Run a list of commands on the Hyper-V system
  # @param commands [Array<Array(String,Hash)>] a list of commands with their arguments to run
  # @param skip_json [Boolean] should the return value be given as-is, instead of being sent as JSON
  # @param target_computer [String,nil] the computer to execute the command on, in case of clustering
  # @param operation_timeout [Integer,nil] a per-call operation window routed onto a long_operation_connection
  # @param retryable [Boolean] may a lost response retry the call (false for mutating calls)
  # @param options [Hash] additional options for the call
  # The whole list is ONE joined script on the reused shell — `runs` counts
  # returned round trips, so a lost response re-runs the joined script.
  # One call addresses one machine: several target_computers used to answer
  # with only the LAST machine's output, decoded once — fan out over the
  # targets yourself, one call each.
  def run_cmdlist(commands, skip_json: false, target_computer: nil, # rubocop:disable Metrics/ParameterLists
                  operation_timeout: nil, retryable: true, **options)
    raise ArgumentError, 'run_cmdlist needs at least one command' if commands.empty?

    targets = [target_computer].flatten.compact
    raise ArgumentError, "run_cmdlist addresses one machine; got #{targets.size} targets" if targets.size > 1

    targets << '.' if targets.empty?

    Fog::Logger.debug "run_cmdlist given unknown meta-arguments: #{options.keys.join ', '}" if options.any?

    out = nil
    targets.each do |computer|
      conn = winrm_connection(computer, operation_timeout: operation_timeout)
      # Build pscalls before shell claim: the version probe reuses a shell and would deadlock.
      pscalls = commands.map.with_index do |(command, args), idx|
        last = idx == commands.size - 1
        build_pscall(command, _to_json: last && !skip_json, **args)
      end
      pscalls = [pscalls.join("\n")]

      # One runspace per connection, reused.
      with_reusable_shell(conn, retryable: retryable) do |run|
        pscalls.each do |pscall|
          script = Array(pscall).join("\n")
          Fog::Logger.debug "PS; >>> \"#{loggable(script, script).split("\n").join("\n\t")}\"" if Fog::Logger[:debug]

          out = run.call(script)
          if Fog::Logger[:debug]
            Fog::Logger.debug "PS; <<< OUT=[#{loggable(out.stdout, script).inspect}] " \
                              "ERR=[#{loggable(out.stderr, script).inspect}] EXIT=[#{out.exitcode}]"
          end

          is_success = out.exitcode.zero? &&
                       (!out.stderr.include?('FullyQualifiedErrorId') || run.call('$?').stdout.strip.downcase == 'true')

          next if is_success

          shown = LocalExecOutput.new(loggable(out.stdout, script), loggable(out.stderr, script), out.exitcode)
          raise Fog::Hyperv::Errors::PSError.new(shown, "When executing #{loggable(script, script)}")
        end
      end
    end

    return out if skip_json

    Fog::Hyperv.decode_json_body!(out.stdout, 'the command', blank: nil)
  end

  # Perform a WQL query against the Hyper-V system
  # @param query [String] a complete WQL query to perform
  # @param _namespace [String] the namespace to perform the call in
  # @param where [Hash] rejected: WHERE arguments are no longer supported
  # @return [Hash] the return hash from the WQL query
  def run_wql(query, _namespace: 'root/virtualization/v2', **where)
    raise ArgumentError, 'run_wql takes a complete query; WHERE arguments are not supported' if where.any?

    Fog::Logger.debug "WQL; in #{_namespace} >>> #{query}"
    # A transport that answers no xml_fragment answers nil: the callers treat a
    # nil answer as an empty one (an absent row is a confident no, never a crash).
    data = winrm_connection.run_wql(query, "#{_namespace}/*")&.[](:xml_fragment)&.first
    Fog::Logger.debug "WQL; <<< #{data}"

    data
  end

  private

  def ps_version
    return @ps_version if @ps_version

    ensure_host_discovered!
    @ps_version ||= run_cmd('$PSVersionTable.PSVersion', _ps_version: 1)
  end

  def build_pscall(command, _by_id: nil, _return_fields: nil, _always_include: [], **options)
    # build_call ignores the version when the args are empty (the bare cmdlet
    # rides) — no discovery RTT for a version a bare call never uses.
    _ps_version = options.delete(:_ps_version) { options.empty? ? 5 : ps_version[:major] }
    _to_json = options.delete(:_to_json) { true }

    pipeline = []
    pipeline << "Where-Object {$_.id -eq '#{Fog::Hyperv::Utils::PsQuote.escape(_by_id.to_s)}'}" if _by_id
    # Fields ride single-quoted literals through PsQuote.
    if _return_fields
      fields = Fog::Hyperv.camelize([_return_fields].flatten)
                          .map { |field| Fog::Hyperv::Utils::PsQuote.quote(field.to_s) }
                          .join(',')
      pipeline << "Select #{fields}"
    end
    pipeline << 'ConvertTo-Json -Compress -Depth 1' if _to_json

    invalid_opts = options.select { |k, _| k.to_s.start_with? '_' }
    Fog::Logger.debug "build_pscall given unexpected meta-arguments: #{invalid_opts.keys.join ', '}" if invalid_opts.any?

    options.reject! { |k, _| k.to_s.start_with?('_') }
    options.reject! do |k, v|
      !_always_include.include?(k) && (v.nil? || v.is_a?(FalseClass) || (v.is_a?(String) && v.empty?))
    end
    # Unclaimed nils/false are dropped above; claimed nils ride the JSON
    # round-trip to bind as $null.
    # @note The options ride uncamelized: build_optmap camelizes exactly once
    # — a second pass here would collapse internal capitals (LiteralPath →
    # Literalpath) before the map ever builds.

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

    registered_host.split('.').first == wanted && !Fog::Hyperv::Utils::HostInput.ip_literal?(registered_host)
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
    return false if scvmm?
    return false unless supports_clusters?

    names = @cluster_node_names ||= discover_cluster_node_names
    Array(names).any? do |node|
      host_matches?(wanted, node) || (!endpoint_domain.nil? && host_matches?(wanted, "#{node}.#{endpoint_domain}"))
    end
  end

  def endpoint_domain
    host = URI.parse(@hyperv_endpoint.to_s).host.to_s
    suffix = host.include?('.') ? host.split('.', 2).last : nil
    suffix unless Fog::Hyperv::Utils::HostInput.ip_literal?(host)
  rescue URI::Error
    nil
  end

  # The cluster's node names, read from the already-authorized endpoint.
  def discover_cluster_node_names
    nodes = run_cmd('Get-ClusterNode', _return_fields: %i[name])
    Fog::Hyperv.wrap_rows(nodes).map { |node| node[:name].to_s.strip.downcase }.reject(&:empty?)
  rescue StandardError => e
    Fog::Logger.debug "cluster node admission read failed: #{e.message}"
    nil
  end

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
end
