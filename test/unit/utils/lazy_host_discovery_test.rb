# frozen_string_literal: true

require 'test_helper'

# A brand new client used to open one full PowerShell shell inside connect()
# for the endpoint's names, and a SECOND one on the first cmdlet for the
# PowerShell version — ten to twelve round trips of pure preamble before any
# useful work, on every Fog::Compute.new. Both answers now ride ONE probe,
# and the probe rides the first ask that needs it: a client that only ever
# speaks WQL (valid?, the cluster-support probe) pays no PowerShell shell at
# all.
class UnitLazyHostDiscoveryTest < Minitest::Test
  class FakeConnection
    attr_reader :logger

    def initialize(endpoint)
      @connection_opts = { endpoint: endpoint }
      @logger = Struct.new(:level).new(nil)
    end
  end

  class OfflineClient < Fog::Hyperv::Compute::Real
    attr_reader :cmd_calls
    attr_accessor :probe_stdout

    def initialize(options)
      @cmd_calls = []
      @probe_stdout = "HV-NODE1; hv-node1.example.com;5;1\r\n"
      super
    end

    private

    # The real connect() minus the wire, kept faithful: registration only,
    # no discovery.
    def connect(endpoint = nil)
      endpoint ||= @hyperv_endpoint
      conn = FakeConnection.new(endpoint)
      @connections[URI.parse(endpoint).host] = conn
      if endpoint == @hyperv_endpoint
        @connection = conn
        @connections['.'] = conn
        @connections['localhost'] = conn
      end
      conn
    end

    def run_cmd(cmd, **opts)
      @cmd_calls << [cmd, opts]
      return { major: 5, minor: 1 } if cmd.include?('$PSVersionTable.PSVersion') && !cmd.include?('$env:computerName')

      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(@probe_stdout, '', 0)
    end

    def run_wql(query, _namespace: 'root/virtualization/v2', **_where)
      @cmd_calls << ["WQL:#{query}", _namespace]
      { name: 'HYPERV-HOST' }
    end
  end

  def setup
    @client = OfflineClient.new(
      hyperv_endpoint: 'http://hv-node1.example.com:5985/wsman',
      hyperv_username: 'test',
      hyperv_password: 'test'
    )
  end

  def probes(client = @client)
    client.cmd_calls.select { |cmd, _opts| cmd.include?('$env:computerName') }
  end

  # The whole point: standing up a client asks a machine nothing.
  def test_construction_asks_the_endpoint_nothing
    assert_empty @client.cmd_calls, 'connect() registers; it no longer dials a shell'
  end

  # A WQL-only client — the valid?/supports_clusters? shape — never pays a
  # PowerShell shell at all.
  def test_a_wql_only_client_never_opens_a_powershell_shell
    assert_predicate @client, :valid?
    assert_predicate @client, :supports_clusters?

    assert_empty probes(@client), 'WQL answers need no self-report'
  end

  # Names AND version come back on the one probe: the first read that needs
  # the version must not open a shell of its own.
  # rubocop:disable Minitest/MultipleAssertions -- the merge is pinned from both sides at once
  def test_the_version_rides_the_names_probe
    assert_equal({ major: 5, minor: 1 }, @client.send(:ps_version))

    assert_equal 1, probes(@client).size, 'one shell for names and version together'
    probe = probes(@client).first.first

    assert_includes probe, '$env:computerName'
    assert_includes probe, '$PSVersionTable.PSVersion.Major'
    refute_includes @client.cmd_calls.map(&:first), '$PSVersionTable.PSVersion'
  end
  # rubocop:enable Minitest/MultipleAssertions

  # The probe answers once per client: a second named ask, and a later
  # version read, both live off what the first one said.
  def test_the_self_report_is_asked_once_per_client
    @client.send(:connection, 'hv-node1')
    @client.send(:connection, 'hv-node1.example.com')

    assert_equal 1, probes(@client).size, 'the self-report is not a per-call toll'
    assert_equal ['hv-node1', 'hv-node1.example.com'], @client.local_host_names
    assert_predicate @client.local_host_names, :frozen?
  end

  # "Is this machine at least version X" reads from the machine's side: a
  # host at 5.1 IS a 5 (and a 5.1) host and IS NOT a 6 host — the comparison
  # shipped requested-first and answered the question backwards.
  # rubocop:disable Minitest/MultipleAssertions -- both sides of the ordering, each at a boundary
  def test_at_least_reads_from_the_machines_side
    assert @client.send(:ps_version?, '5')
    assert @client.send(:ps_version?, '5.1')
    refute @client.send(:ps_version?, '6')
    refute @client.send(:ps_version?, '5.2')
  end
  # rubocop:enable Minitest/MultipleAssertions

  # A machine that answers names but no version arm (older build, garbled
  # answer) keeps its aliases, and the version falls back to its own probe
  # — the merge may shortcut the version question, never break it.
  # rubocop:disable Minitest/MultipleAssertions -- the fallback must hold names AND re-ask version
  def test_a_probe_without_the_version_arm_falls_back_to_the_version_probe
    @client.probe_stdout = "HV-NODE1; hv-node1.example.com\r\n"

    assert_equal({ major: 5, minor: 1 }, @client.send(:ps_version))
    assert_equal 1, probes(@client).size
    assert_includes @client.cmd_calls.map(&:first), '$PSVersionTable.PSVersion'
    assert_equal ['hv-node1', 'hv-node1.example.com'], @client.local_host_names
  end
  # rubocop:enable Minitest/MultipleAssertions
end
