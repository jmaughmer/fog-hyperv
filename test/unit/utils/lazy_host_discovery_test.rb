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
      @probe_stdout = "NODE1; node1.example.com;5;1\r\n"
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
      return [{ name: 'lab-cluster', id: '9ed9b1a4-2b40-4f0a-81c1-8f0f9a111111' }] if cmd == 'Get-Cluster'

      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(@probe_stdout, '', 0)
    end

    def run_wql(query, _namespace: 'root/virtualization/v2', **_where)
      @cmd_calls << ["WQL:#{query}", _namespace]
      { name: 'HYPERV-HOST' }
    end
  end

  def setup
    @client = OfflineClient.new(
      hyperv_endpoint: 'http://node1.example.com:5985/wsman',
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
  # One probe, checked from both sides at once.
  # rubocop:disable-next Minitest/MultipleAssertions
  def test_the_version_rides_the_names_probe
    assert_equal({ major: 5, minor: 1 }, @client.send(:ps_version))

    assert_equal 1, probes(@client).size, 'one shell for names and version together'
    probe = probes(@client).first.first

    assert_includes probe, '$env:computerName'
    assert_includes probe, '$PSVersionTable.PSVersion.Major'
    refute_includes @client.cmd_calls.map(&:first), '$PSVersionTable.PSVersion'
  end

  # The probe answers once per client: a second named ask, and a later
  # version read, both live off what the first one said.
  def test_the_self_report_is_asked_once_per_client
    @client.send(:connection, 'node1')
    @client.send(:connection, 'node1.example.com')

    assert_equal 1, probes(@client).size, 'the self-report is not a per-call toll'
    assert_equal ['node1', 'node1.example.com'], @client.local_host_names
    assert_predicate @client.local_host_names, :frozen?
  end

  # "Is this machine at least version X" reads from the machine's side: a
  # host at 5.1 IS a 5 (and a 5.1) host and IS NOT a 6 host — the comparison
  # shipped requested-first and answered the question backwards.
  # Both sides of the ordering, each at a boundary.
  # rubocop:disable-next Minitest/MultipleAssertions
  def test_at_least_reads_from_the_machines_side
    assert @client.send(:ps_version?, '5')
    assert @client.send(:ps_version?, '5.1')
    refute @client.send(:ps_version?, '6')
    refute @client.send(:ps_version?, '5.2')
  end

  # A machine that answers names but no version arm (older build, garbled
  # answer) keeps its aliases, and the version falls back to its own probe
  # — the merge may shortcut the version question, never break it.
  # The fallback must hold names AND re-ask version.
  # rubocop:disable-next Minitest/MultipleAssertions
  def test_a_probe_without_the_version_arm_falls_back_to_the_version_probe
    @client.probe_stdout = "NODE1; node1.example.com\r\n"

    assert_equal({ major: 5, minor: 1 }, @client.send(:ps_version))
    assert_equal 1, probes(@client).size
    assert_includes @client.cmd_calls.map(&:first), '$PSVersionTable.PSVersion'
    assert_equal ['node1', 'node1.example.com'], @client.local_host_names
  end

  # The consumer constructs a client per web request; a per-instance probe made
  # every page pay the shell handshake again. The self-report is shared across
  # clients of one endpoint while fresh — the second client asks nothing.
  def test_the_self_report_is_shared_across_clients_on_one_endpoint
    @client.send(:ps_version)

    other = OfflineClient.new(
      hyperv_endpoint: 'http://node1.example.com:5985/wsman',
      hyperv_username: 'test',
      hyperv_password: 'test'
    )
    other.probe_stdout = "OTHERNAME; other.example.com;9;9\r\n"

    assert_equal ['node1', 'node1.example.com'], other.local_host_names,
                 'the shared identity answers, not a fresh ask of this instance'
    assert_empty probes(other), 'a fresh client of a known endpoint asks the machine nothing'
    assert_equal({ major: 5, minor: 1 }, other.send(:ps_version), 'the version rides the shared entry too')
    assert_empty probes(other)
  end

  # The cache is keyed by endpoint, not global: a second machine still answers
  # for itself.
  def test_another_endpoint_still_asks_for_its_own_names
    @client.send(:ps_version)

    other = OfflineClient.new(
      hyperv_endpoint: 'http://node2.example.com:5985/wsman',
      hyperv_username: 'test',
      hyperv_password: 'test'
    )
    other.probe_stdout = "NODE2; node2.example.com;5;1\r\n"

    assert_equal ['node2', 'node2.example.com'], other.local_host_names
    assert_equal 1, probes(other).size, 'each endpoint is asked once, not every client of it'
  end

  # A rename lives inside the TTL and must not live forever: an expired entry
  # re-asks, and the re-asked answer wins.
  def test_the_shared_identity_expires_and_reasks
    @client.send(:ps_version)

    _, entry = Fog::Hyperv::Utils::Winrm.host_identity_cache.find do |key, _val|
      key.start_with?('identity|http://node1.example.com:5985|')
    end
    refute_nil entry, 'the first ask records the endpoint'
    entry[:at] -= Fog::Hyperv::Utils::Winrm::HOST_IDENTITY_TTL + 60

    other = OfflineClient.new(
      hyperv_endpoint: 'http://node1.example.com:5985/wsman',
      hyperv_username: 'test',
      hyperv_password: 'test'
    )
    other.probe_stdout = "RENAME; rename.example.com;5;1\r\n"

    assert_equal ['rename', 'rename.example.com'], other.local_host_names
    assert_equal 1, probes(other).size, 'an expired entry pays one fresh probe, not silence'
  end

  # A probe that answered names without a version arms the names cache but
  # never claims a version: the next client lives on the names and asks the
  # version question itself.
  def test_a_versionless_answer_shares_names_without_faking_a_version
    @client.probe_stdout = "NODE1; node1.example.com\r\n"
    @client.send(:ps_version)

    other = OfflineClient.new(
      hyperv_endpoint: 'http://node1.example.com:5985/wsman',
      hyperv_username: 'test',
      hyperv_password: 'test'
    )

    assert_equal ['node1', 'node1.example.com'], other.local_host_names
    assert_empty probes(other), 'the names are shared even when the version was not'
    assert_equal({ major: 5, minor: 1 }, other.send(:ps_version), 'the version question survives')
  end

  def another_client(endpoint = 'http://node1.example.com:5985/wsman')
    OfflineClient.new(hyperv_endpoint: endpoint, hyperv_username: 'test', hyperv_password: 'test')
  end

  def cluster_reads(client = @client)
    client.cmd_calls.count { |cmd, _opts| cmd == 'Get-Cluster' }
  end

  # The whole-cluster listing changes rarely while the consumer builds a client
  # per web request; a full read is shared across clients of one endpoint.
  def test_the_full_cluster_listing_is_shared_across_clients_on_one_endpoint
    @client.get_cluster
    assert_equal 1, cluster_reads

    other = another_client
    other.get_cluster

    assert_equal 0, cluster_reads(other), 'a fresh client of a known endpoint re-reads nothing'
  end

  # Sharing rides the FULL listing only: a read filtered by id or name asks the
  # machine, because the cached page may not hold that member.
  def test_a_filtered_cluster_read_always_asks_the_machine
    @client.get_cluster

    other = another_client
    other.get_cluster(_by_id: '9ed9b1a4-2b40-4f0a-81c1-8f0f9a111111')
    other.get_cluster(name: 'lab-cluster')

    assert_equal 2, cluster_reads(other), 'filtered reads ride the wire, not the shared page'
  end

  # Expiry re-reads, and another endpoint was always its own question.
  def test_the_shared_cluster_listing_expires_and_reasks
    @client.get_cluster

    match = lambda do
      Fog::Hyperv::Utils::Winrm.host_identity_cache.find do |key, _val|
        key.start_with?('http://node1.example.com:5985|') && key.end_with?('|cluster-listing')
      end
    end
    _, entry = match.call
    refute_nil entry, 'the first full read records the endpoint'
    entry[:at] -= Fog::Hyperv::Utils::Winrm::CLUSTER_LISTING_CACHE_TTL + 60

    other = another_client
    other.get_cluster

    assert_equal 1, cluster_reads(other), 'an expired page pays one fresh read, not silence'
    refute_nil match.call, 'the re-read repopulates the shared page'
  end

  def test_another_endpoint_reads_its_own_cluster_listing
    @client.get_cluster

    other = another_client('http://node2.example.com:5985/wsman')
    other.get_cluster

    assert_equal 1, cluster_reads(other), 'each endpoint is read for itself'
  end

  # --- the shared store is keyed by the connection's IDENTITY, not its host --

  def isolated_client(**over)
    OfflineClient.new({ hyperv_endpoint: 'http://node1.example.com:5985/wsman',
                        hyperv_username: 'test', hyperv_password: 'test' }.merge(over))
  end

  # The store is shared by clients that would open the SAME connection. Every
  # auth/transport ivar the connection is built from must therefore sit in the
  # key: a client rotated to new credentials reading the old client's cached
  # identity is a wrong answer delivered as a fast one.
  def test_each_auth_or_transport_difference_is_its_own_listing
    @client.get_cluster

    [
      { hyperv_endpoint: 'http://node1.example.com:5986/wsman' },
      { hyperv_username: 'other' },
      { hyperv_password: 'rotated' },
      { hyperv_ssl_verify: false },
      { hyperv_ca_trust_path: 'C:\\certs\\ca.pem' },
      { hyperv_transport: 'ssl' },
      { hyperv_realm: 'CORP' },
      { hyperv_service: 'WSMAN-alt' },
      { hyperv_client_cert: 'C:\\certs\\client.pem' },
      { hyperv_client_key: 'C:\\certs\\client.key' },
      { hyperv_key_pass: 'passphrase' }
    ].each do |difference|
      other = isolated_client(**difference)
      other.get_cluster

      assert_equal 1, cluster_reads(other),
                   "#{difference.inspect} must ask for itself, never read the first client's page"
    end
  end

  def test_rotated_credentials_never_read_the_old_identity
    @client.send(:ps_version)

    rotated = isolated_client(hyperv_password: 'rotated')
    rotated.local_host_names

    assert_equal 1, probes(rotated).size, 'a password rotation re-asks; it does not replay'
  end

  # The store hands across deep copies: a consumer that mutates its page —
  # renaming a row, appending an entry — must corrupt its own copy only.
  def test_a_mutated_page_cannot_rewrite_the_store
    page = @client.get_cluster
    page.first[:name] = 'MUTATED'
    page << { name: 'injected', id: 'not-a-cluster' }

    consumer = another_client
    fresh = consumer.get_cluster

    assert_equal 0, cluster_reads(consumer), 'the page is still fresh: the read is shared, not re-asked'
    assert_equal ['lab-cluster'], fresh.map { |row| row[:name] },
                 "the next consumer gets the store's page, not the mutated one"
  end

  # The endpoint contract refuses both shapes at construction: a blank URL,
  # and no endpoint at all — this provider connects to a machine.
  def test_an_absent_or_blank_endpoint_is_refused_at_construction
    assert_raises(Fog::Hyperv::Errors::InvalidHostInput) do
      OfflineClient.new(hyperv_endpoint: '', hyperv_username: 'test', hyperv_password: 'test')
    end
    assert_raises(Fog::Hyperv::Errors::InvalidHostInput) do
      OfflineClient.new(hyperv_username: 'test', hyperv_password: 'test')
    end
  end

  # The construction contract above means every public client is keyable, so
  # the store's last line of defense — an endpoint that cannot be keyed has
  # no safe sharing scope, every read rides the wire and nothing is stored —
  # is checked at its own seam: a forced unkeyable endpoint.
  def test_an_endpoint_that_cannot_be_keyed_bypasses_the_store
    unkeyed = OfflineClient.new(
      hyperv_endpoint: 'http://node1.example.com:5985/wsman',
      hyperv_username: 'test',
      hyperv_password: 'test'
    )
    unkeyed.instance_variable_set(:@hyperv_endpoint, nil)

    unkeyed.get_cluster
    unkeyed.get_cluster
    assert_equal 2, cluster_reads(unkeyed), 'no key, no store: both full reads ask the machine'

    unkeyed.local_host_names
    assert_equal 1, probes(unkeyed).size
    assert_empty Fog::Hyperv::Utils::Winrm.host_identity_cache,
                 'an unkeyable endpoint never enters the shared store'
  end
end
