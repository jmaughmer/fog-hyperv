# frozen_string_literal: true

require 'test_helper'

# Measured on the lab cluster: Add-ClusterVirtualMachineRole SUCCEEDED — group
# created, VM intact — and fog raised Fog::JSON::DecodeError: unexpected
# character: 'Warning:' at line 1 column 1. Failover-clustering cmdlets write
# their remote-execution advisory as a Warning record, PowerShell renders the
# warning/verbose/debug/information streams onto the shell's stdout, and
# run_cmdlist parses stdout as the JSON payload. Stop-ClusterNode was measured
# rendering roughly 29 such lines in one call. The contract these tests pin: a
# rendered cmdlet call merges those four streams into its success stream —
# Windows PowerShell 5.1 (measured on the lab node) rejects `cmd 3>&2` as a
# parse error, and that parse error even exits 0, so n>&2 is not an option —
# and a router immediately behind the call recognises the record types and
# hands them to the host's error channel, which was measured to arrive on
# WinRM stderr without producing an error record. Expressions and raw scripts
# are left exactly as they were, and a cmdlet call's stdout carries nothing
# but the payload.
class UnitStdoutHygieneTest < Minitest::Test
  # Records the exact strings that would go down the wire and answers a fixed
  # JSON body so the parse path stays exercised. The $? probe answers like a
  # shell whose last statement succeeded.
  class RecordingShell
    attr_reader :runs

    def initialize(stdout:, stderr: '')
      @runs = []
      @stdout = stdout
      @stderr = stderr
    end

    def run(script)
      @runs << script
      return Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('True', '', 0) if script == '$?'

      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(@stdout, @stderr, 0)
    end
  end

  # Stands in for the WinRM::Connection run_cmdlist shells on: connect() is
  # replaced below the way the exact-host tests replace it, so nothing dials.
  # The cache scan reads the endpoint out of @connection_opts, so it rides here
  # the way the gem's own connection carries it.
  class RecordingConnection
    def initialize(endpoint, shell)
      @shell = shell
      @connection_opts = { endpoint: endpoint }
    end

    # The client keeps ONE shell per connection open (persistent runspace
    # reuse) — the block-less shape is the real ruby-winrm API, and the same
    # shell answers every call made through this connection.
    def shell(_kind)
      @shell
    end
  end

  class OfflineClient < Fog::Hyperv::Compute::Real
    attr_reader :recording_shell
    attr_accessor :mock_ps_major

    def initialize(options)
      @recording_shell = RecordingShell.new(stdout: '{"Name":"NODE1"}')
      super
    end

    private

    def connect(endpoint = nil)
      endpoint ||= @hyperv_endpoint
      conn = RecordingConnection.new(endpoint, @recording_shell)
      @connections[URI.parse(endpoint).host] = conn
      if endpoint == @hyperv_endpoint
        @connection = conn
        @connections['.'] = conn
        @connections['localhost'] = conn
      end
      conn
    end

    def discover_host_names(_fqdn)
      [nil, nil]
    end

    # build_pscall asks the machine's PowerShell major version once and caches
    # it; answered here (dialable) so the recorder holds exactly the runs the
    # tests asked for, and the render assertions read what they mean.
    def ps_version
      { major: @mock_ps_major || 5, minor: 1 }
    end
  end

  ROUTER = Fog::Hyperv::Utils::Winrm::ADVISORY_ROUTER

  # The router stated as bytes here, independent of the lib constant every
  # other assertion in this file interpolates: a refactor of the constant
  # could otherwise move the render without any assertion noticing, and these
  # are the bytes measured on the node.
  HAND_BUILT_ROUTER = 'ForEach-Object { if ($_ -is [System.Management.Automation.WarningRecord] ' \
                      '-or $_ -is [System.Management.Automation.VerboseRecord] ' \
                      '-or $_ -is [System.Management.Automation.DebugRecord] ' \
                      '-or $_ -is [System.Management.Automation.InformationRecord]) ' \
                      '{ $Host.UI.WriteErrorLine($_.GetType().Name.Replace(\'Record\', \'\').ToUpper() + \': \' + $_.ToString()) } ' \
                      'else { $_ } }'

  def setup
    @client = OfflineClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
    @shell = @client.recording_shell
  end

  def cmdlet_run
    @shell.runs.find { |run| run.include?('ConvertTo-Json') || run.include?('3>&1') }
  end

  # The exact rendered shape: splat, stream merges, the router, then the JSON
  # pipe — the advisories are pulled out of the stream before ConvertTo-Json
  # ever sees them, which is what keeps the payload the only thing on stdout.
  def test_the_cmdlet_call_merges_the_noise_streams_into_a_router
    @client.run_cmd('Get-VMHardDiskDrive', vmname: 'web1')

    assert_match(/Get-VMHardDiskDrive @\S+ 3>&1 4>&1 5>&1 6>&1/, cmdlet_run)
    assert_match(/ 3>&1 4>&1 5>&1 6>&1 \| #{Regexp.escape(ROUTER)} \| ConvertTo-Json/, cmdlet_run)
  end

  # The requests that wrote the warnings this fix exists for are all piped —
  # $Cluster | Get-ClusterNode, $VM | Set-VM, $DVD | Set-VMDvdDrive — and a
  # merge that only rode bare cmdlet calls would leave every measured
  # failure exactly as it was. The redirect binds to the LAST command of the
  # pipe, which is the cmdlet writing the advisories, so the rendered call
  # carries the merge and the router after the pipe and before the JSON arm.
  def test_a_piped_cmdlet_call_merges_the_noise_streams_into_a_router
    @client.run_cmdlist(
      [['$Cluster = Get-Cluster', {}], ['$Cluster | Get-ClusterNode', { name: 'node1' }]],
      skip_json: false
    )

    piped = @shell.runs.find { |run| run.include?('Get-ClusterNode') }

    assert_match(/\$Cluster \| Get-ClusterNode @\S+ 3>&1 4>&1 5>&1 6>&1/, piped)
    assert_match(/ 3>&1 4>&1 5>&1 6>&1 \| #{Regexp.escape(ROUTER)} \| ConvertTo-Json/, piped)
  end

  # The payload lives on the success stream: it must never be merged, and
  # nothing may target stream 2 — 5.1 (measured) answers any n>&2 with the
  # "reserved for future use" parse error that then silently exits 0.
  def test_the_success_stream_is_never_merged_and_nothing_targets_the_error_stream
    @client.run_cmd('Get-VMHardDiskDrive', vmname: 'web1')

    @shell.runs.each do |script|
      script.lines.each do |line|
        refute_match(/(^|\s)1>&/, line)
        refute_match(/&2/, line)
      end
    end
  end

  # The router recognises exactly the four advisory record types — all four
  # measured on the lab node arriving under n>&1 with those names — and hands
  # them to the host's error channel, which produces no error record.
  def test_the_router_names_the_four_advisory_types_and_the_host_error_channel
    expected = %w[Warning Verbose Debug Information].map do |kind|
      "System.Management.Automation.#{kind}Record"
    end

    assert_includes ROUTER, '$Host.UI.WriteErrorLine'
    assert_empty expected.reject { |type| ROUTER.include?(type) }
  end

  # The version and discovery probes are expressions, not command invocations
  # carrying cmdlet advisories — they must render untouched. (Whitespace-
  # flexible: build_call leaves a double space where an empty @Args splat was
  # stripped — that is the base render, and this test is about what is NOT
  # added to it.)
  def test_expressions_render_exactly_as_they_used_to
    @client.run_cmd('$PSVersionTable.PSVersion', _ps_version: 1)

    probe = @shell.runs.find { |run| run.include?('PSVersionTable') }

    assert_match(/\$PSVersionTable\.PSVersion\s+\| ConvertTo-Json/, probe)
    refute_includes probe, '3>&1'
    refute_includes probe, 'ForEach-Object'
  end

  # A raw script is a script: the boundary of this fix is the cmdlet call, and
  # claiming to clean raw scripts would be a false advertisement. It renders
  # as it always did.
  def test_raw_scripts_render_exactly_as_they_used_to
    @client.run_cmdlist([['$x = 1; Get-VM $x', {}]], skip_json: true)

    script_run = @shell.runs.find { |run| run.include?('$x = 1') }

    refute_includes script_run, '3>&1'
    assert_includes script_run, '$x = 1; Get-VM $x'
  end

  # separate_calls is documented on run_cmdlist but its per-call pscalls are
  # Arrays, which the first method call on the loop variable used to receive:
  # the runs now join and reach the shell intact, each still merged-and-routed.
  def test_separate_calls_reach_the_shell_intact_and_routed
    @client.run_cmdlist([['Get-VM', {}], ['Get-VHD', {}]], separate_calls: true, skip_json: true)

    # the opening run carries the session settings along with its command;
    # no separate settings run exists on this shell
    script_runs = @shell.runs.reject { |run| run == Fog::Hyperv::Utils::Winrm::SHELL_SETTINGS }

    assert_equal 2, script_runs.size
    assert_match(/Get-VM\s+3>&1 4>&1 5>&1 6>&1 \| #{Regexp.escape(ROUTER)}/, script_runs[0])
    assert_match(/Get-VHD\s+3>&1 4>&1 5>&1 6>&1 \| #{Regexp.escape(ROUTER)}/, script_runs[1])
  end

  # The session settings belong to the runspace, and the runspace is now
  # session-long: they ride the shell's opening script, and no caller's
  # script carries them again.
  def test_the_session_settings_ride_the_shell_opening_once
    @client.run_cmd('Get-VMHardDiskDrive', vmname: 'web1')
    @client.run_cmd('Get-VHD', path: 'C:\\VMs\\web1\\disk.vhdx', _skip_json: true)

    settings_runs = @shell.runs.grep(/ProgressPreference/)

    assert_equal 1, settings_runs.size, 'the reused runspace is configured once, at opening'
    assert settings_runs.first.start_with?(Fog::Hyperv::Utils::Winrm::SHELL_SETTINGS),
           'the settings ride the opening script ahead of its command'
  end

  # The retry probe reads $? at session scope — it is a probe, not a cmdlet
  # call, and goes to the shell alone. (The router itself leaves $? untouched
  # when it routes an advisory — measured on the node — so this probe cannot
  # fire on advisories any more.)
  def test_the_success_retry_run_stays_bare
    @shell.instance_variable_set(:@stderr, 'FullyQualifiedErrorId : boom')

    assert @client.run_cmd('Get-VM', name: 'web1')
    assert_equal '$?', @shell.runs.last
  end

  # One render for every endpoint: the PS 4 gate left with Server 2012 R2, so
  # the probed version cannot change a cmdlet render — only the optmap's PS 6
  # splat shape answers to the version now, and 4 and 5 build the same bytes.
  def test_the_render_is_the_measured_bytes_for_any_probed_version
    assert_equal HAND_BUILT_ROUTER, ROUTER, 'the router bytes are the measured render'

    @client.mock_ps_major = 4
    @client.run_cmd('Get-VM', name: 'web1')
    # the opening run wears the session settings ahead of its command;
    # the version-invariant claim is about the render under them
    at_four = @shell.runs.last.delete_prefix("#{Fog::Hyperv::Utils::Winrm::SHELL_SETTINGS}\n")

    @client.mock_ps_major = 5
    @client.run_cmd('Get-VM', name: 'web1')

    assert_equal at_four, @shell.runs.last, 'no version answer widens or narrows the merge'
    assert_includes @shell.runs.last, ' 3>&1 4>&1 5>&1 6>&1'
  end

  # The payload reaching the parse path decodes — the live lab rows prove the
  # remote now renders a warning-emitting cmdlet call as payload-only stdout
  # with the advisory on stderr.
  def test_the_parsed_reply_is_the_payload_not_the_shell_chatter
    reply = @client.run_cmd('Get-VM', name: 'web1')

    assert_equal({ name: 'NODE1' }, reply)
  end
end
