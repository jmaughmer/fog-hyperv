# frozen_string_literal: true

require 'test_helper'

class UnitConnectionTest < Minitest::Test
  # Fog::Hyperv::Compute::Real opens a WinRM connection on initialize, the
  # connection state checks under test do not need one
  class OfflineClient < Fog::Hyperv::Compute::Real
    def connect(_endpoint = nil)
      nil
    end
  end

  def setup
    @client = OfflineClient.new(
      hyperv_endpoint: 'http://hyperv.example:5985/wsman',
      hyperv_username: 'test',
      hyperv_password: 'test'
    )
  end

  # run_wql resolves the xml_fragment list itself and hands back the first
  # instance of the query, so the checks read the projected field off it
  def test_valid_for_a_reachable_hyper_v_host
    @client.stub(:run_wql, { name: 'HYPERV-HOST' }) do
      assert_predicate @client, :valid?
    end
  end

  def test_invalid_when_the_query_returns_no_instance
    @client.stub(:run_wql, {}) do
      refute_predicate @client, :valid?
    end
  end

  def test_invalid_when_the_host_can_not_be_reached
    @client.stub(:run_wql, ->(*_args, **_opts) { raise 'WSMAN: the server is not available' }) do
      refute_predicate @client, :valid?
    end
  end

  def test_supports_clusters_for_a_clustered_host
    @client.stub(:run_wql, { name: 'Cluster Group' }) do
      assert_predicate @client, :supports_clusters?
    end
  end

  def test_no_cluster_support_without_the_cluster_namespace
    @client.stub(:run_wql, ->(*_args, **_opts) { raise 'WSMAN: invalid namespace' }) do
      refute_predicate @client, :supports_clusters?
    end
  end

  # run_wql appends the /* of the namespace itself, passing it in doubled it
  def test_cluster_query_targets_the_mscluster_namespace
    namespaces = []
    @client.define_singleton_method(:run_wql) do |_query, _namespace: nil, **_opts|
      namespaces << _namespace
      { name: 'Cluster Group' }
    end

    assert_predicate @client, :supports_clusters?
    assert_equal ['root/mscluster'], namespaces
  end

  def test_run_wql_refuses_where_arguments
    assert_raises(ArgumentError) { @client.run_wql('SELECT * FROM Msvm_ComputerSystem', name: 'x') }
  end

  # ---------------------------------------------------------------- other machines
  #
  # A second node is addressed on the configured endpoint's own scheme, port and
  # path: until this was derived, a second node was always asked on plain
  # HTTP/5985, so a cluster with WinRM on 5986 over HTTPS could not be managed.
  # the contract moved that derivation out of connection()'s reach for names outside
  # the configured endpoint set — connection() refuses them — so what these pin
  # is endpoint_for, the derivation itself. connection() gets its own refusal
  # tests in utils/winrm_exact_host_test.rb.

  def test_a_second_node_keeps_the_configured_scheme_port_and_path
    endpoints = []
    client = offline_client('https://hyperv.example:5986/wsman', endpoints)

    assert_equal ['https://node2.example:5986/wsman'], [client.send(:endpoint_for, 'node2.example')]
  end

  # The other half of the same rule: the endpoint that was configured is used as it
  # was given, not rebuilt through the same code path
  def test_the_configured_endpoint_is_used_as_it_was_given
    endpoints = []
    client = offline_client('https://hyperv.example:5986/wsman', endpoints)

    client.winrm_connection

    assert_equal ['https://hyperv.example:5986/wsman'], endpoints
  end

  # A port left out of the configured endpoint is the scheme's default, and that is
  # the port a second node answers on too — pinning URI's behaviour here because
  # writing 443 explicitly is what makes an https listener work
  def test_an_endpoint_without_a_port_keeps_its_scheme_and_path
    endpoints = []
    client = offline_client('https://hyperv.example/wsman', endpoints)

    assert_equal ['https://node2.example:443/wsman'], [client.send(:endpoint_for, 'node2.example')]
  end

  # A client built from neither endpoint nor host is refused at construction —
  # the shape that used to survive the constructor only to die mid-dial, now
  # answered with the endpoint contract's own error instead.
  def test_a_client_without_an_endpoint_is_refused_at_construction
    assert_raises(Fog::Hyperv::Errors::InvalidHostInput) do
      OfflineClient.new(hyperv_username: 'test', hyperv_password: 'test')
    end
  end

  # The the contract contract from this side: a node name that was never registered
  # is refused outright — no completion, no derivation, no dial. The way to
  # reach a second node is its own configured endpoint.
  def test_an_unregistered_node_name_is_refused
    endpoints = []
    client = offline_client('https://hyperv.example:5986/wsman', endpoints)

    assert_raises(Fog::Hyperv::Errors::PSError) { client.winrm_connection('node2') }
    assert_empty endpoints.grep(/node2/), 'nothing is dialed for a refused name'
  end

  # ---------------------------------------------------------------- auth and TLS options
  #
  # ruby-winrm's :negotiate transport always wraps NTLM tokens and never attempts
  # a Kerberos leg, and the connection used to be built with TLS peer
  # verification off no matter what the endpoint was. NTLM is deprecated by its
  # vendor with disabling it by default as the stated end state, and an
  # unverified https listener authenticates nobody, so both are now things a
  # caller can say otherwise about. These pin what a connection is built from.

  def test_an_http_endpoint_carries_no_tls_options
    opts = opts_for 'http://hyperv.example:5985/wsman',
                    hyperv_ssl_verify: false,
                    hyperv_ca_trust_path: '/etc/pki/hyperv-ca.pem'

    refute opts.key?(:no_ssl_peer_verification), 'nothing to verify a peer of over plain http'
    refute opts.key?(:ca_trust_path)
  end

  def test_an_https_endpoint_verifies_the_peer_by_default
    opts = opts_for 'https://hyperv.example:5986/wsman'

    refute opts.key?(:no_ssl_peer_verification), 'verification stays on unless asked off'
  end

  # The opt-out still has to reach the gem, or a self-signed listener inside a
  # closed network is unreachable with no way to say so
  def test_verification_can_be_switched_off
    opts = opts_for 'https://hyperv.example:5986/wsman', hyperv_ssl_verify: false

    assert opts[:no_ssl_peer_verification]
  end

  # A form or a YAML file hands booleans over as strings; 'false' has to mean
  # false and not the truthiness of a non-nil object
  def test_a_string_says_no_the_same_as_the_boolean
    %w[false f no 0 FALSE].each do |given|
      opts = opts_for 'https://hyperv.example:5986/wsman', hyperv_ssl_verify: given

      assert opts[:no_ssl_peer_verification], "#{given.inspect} did not switch verification off"
    end

    opts = opts_for 'https://hyperv.example:5986/wsman', hyperv_ssl_verify: 'true'

    refute opts.key?(:no_ssl_peer_verification)
  end

  # YAML reads an unquoted 0 as the Integer rather than the string, and Ruby
  # counts the Integer as truthy: matched only as a string, a file that said
  # hyperv_ssl_verify: 0 kept verification on while saying it was off
  def test_the_integer_zero_says_no_the_same_as_the_boolean
    opts = opts_for 'https://hyperv.example:5986/wsman', hyperv_ssl_verify: 0

    assert opts[:no_ssl_peer_verification]
  end

  def test_the_tls_trust_and_client_certificate_paths_pass_through
    opts = opts_for 'https://hyperv.example:5986/wsman',
                    hyperv_ca_trust_path: '/etc/pki/hyperv-ca.pem',
                    hyperv_client_cert: '/etc/pki/foreman.crt',
                    hyperv_client_key: '/etc/pki/foreman.key',
                    hyperv_key_pass: 'st3ng'

    assert_equal '/etc/pki/hyperv-ca.pem', opts[:ca_trust_path]
    assert_equal '/etc/pki/foreman.crt', opts[:client_cert]
    assert_equal '/etc/pki/foreman.key', opts[:client_key]
    assert_equal 'st3ng', opts[:key_pass]
  end

  def test_a_client_certificate_needs_an_https_endpoint
    error = assert_raises(ArgumentError) do
      opts_for 'http://hyperv.example:5985/wsman', hyperv_client_cert: '/etc/pki/foreman.crt'
    end

    assert_includes error.message, 'hyperv_client_cert'
    assert_includes error.message, 'hyperv_endpoint'
  end

  # The transports that do not speak NTLM become the default when named, which
  # is what lets a deployment stop depending on a deprecated protocol without
  # having to know the transport names to do it
  def test_the_transport_defaults_follow_what_was_named
    assert_equal :negotiate, opts_for('http://hyperv.example:5985/wsman')[:transport]
    assert_equal :kerberos,
                 opts_for('http://hyperv.example:5985/wsman', hyperv_realm: 'EXAMPLE.COM')[:transport]
    assert_equal :ssl,
                 opts_for('https://hyperv.example:5986/wsman', hyperv_client_cert: '/etc/pki/foreman.crt')[:transport]
    # a realm is asked before a certificate: both named means Kerberos authenticates
    assert_equal :kerberos,
                 opts_for('https://hyperv.example:5986/wsman',
                          hyperv_realm: 'EXAMPLE.COM', hyperv_client_cert: '/etc/pki/foreman.crt')[:transport]
  end

  def test_an_explicit_transport_beats_the_defaults
    opts = opts_for 'https://hyperv.example:5986/wsman',
                    hyperv_transport: 'Negotiate',
                    hyperv_realm: 'EXAMPLE.COM',
                    hyperv_client_cert: '/etc/pki/foreman.crt'

    assert_equal :negotiate, opts[:transport]
  end

  # The gem assembles the Kerberos principal as "<service>/<host>@<realm>" and
  # refuses a kerberos connection with no service — a realm on its own, which is
  # all the Kerberos option has ever carried, could therefore never authenticate
  def test_the_kerberos_principal_is_named
    opts = opts_for 'http://hyperv.example:5985/wsman', hyperv_realm: 'EXAMPLE.COM'

    assert_equal 'WSMAN', opts[:service], 'WinRM listeners answer to WSMAN'

    opts = opts_for 'http://hyperv.example:5985/wsman',
                    hyperv_transport: 'negotiate',
                    hyperv_realm: 'EXAMPLE.COM'

    refute opts.key?(:service), 'a transport that speaks no Kerberos needs no principal'

    opts = opts_for 'http://hyperv.example:5985/wsman',
                    hyperv_realm: 'EXAMPLE.COM',
                    hyperv_service: 'CUSTOMSPN'

    assert_equal 'CUSTOMSPN', opts[:service]
  end

  def test_the_credentials_and_the_realm_reach_the_connection
    opts = opts_for 'https://hyperv.example:5986/wsman', hyperv_realm: 'EXAMPLE.COM'

    assert_equal 'test', opts[:user]
    assert_equal 'test', opts[:password]
    assert_equal 'EXAMPLE.COM', opts[:realm]
    assert_equal 'WSMAN', opts[:service]
    assert_equal 'https://hyperv.example:5986/wsman', opts[:endpoint]
  end

  # ------------------------------------------------------------- timeouts and retries
  #
  # The winrm gem's waits describe a local network: a 60 second operation, a
  # 70 second receive, three shell-open retries ten seconds apart. A path with
  # hundreds of milliseconds of latency and real loss in it may exceed those
  # legitimately, and until now the only lever was patching the gem.

  def test_the_timeouts_and_retries_pass_through
    opts = opts_for 'http://hyperv.example:5985/wsman',
                    hyperv_operation_timeout: 30,
                    hyperv_receive_timeout: 90,
                    hyperv_retry_limit: 5,
                    hyperv_retry_delay: 2

    assert_equal 30, opts[:operation_timeout]
    assert_equal 90, opts[:receive_timeout]
    assert_equal 5, opts[:retry_limit]
    assert_equal 2, opts[:retry_delay]
  end

  # Forms and YAML hand numbers over as strings; the gem takes Integers only
  def test_the_numbers_survive_being_strings
    opts = opts_for 'http://hyperv.example:5985/wsman',
                    hyperv_operation_timeout: '30',
                    hyperv_retry_delay: '2'

    assert_equal 30, opts[:operation_timeout]
    assert_equal 2, opts[:retry_delay]
  end

  # Unset is a decision, not an oversight: the gem's own numbers have to stay
  # in place for everyone who did not ask
  def test_an_unset_number_leaves_the_gem_default_alone
    opts = opts_for 'http://hyperv.example:5985/wsman'

    %i[operation_timeout receive_timeout retry_limit retry_delay].each do |key|
      refute opts.key?(key), "#{key} must be absent unless asked for"
    end
  end

  def test_a_number_that_is_not_a_number_names_the_option
    error = assert_raises(ArgumentError) do
      opts_for('http://hyperv.example:5985/wsman', hyperv_operation_timeout: 'soon')
    end
    assert_includes error.message, 'hyperv_operation_timeout'
  end

  # YAML and hand-typed config carry leading zeros: "08" is eight (base 10,
  # not an octal failure), and "010" is ten (not eight — the octal read).
  def test_a_leading_zero_reads_base_ten
    opts = opts_for 'http://hyperv.example:5985/wsman',
                    hyperv_operation_timeout: '08',
                    hyperv_retry_delay: '010'

    assert_equal 8, opts[:operation_timeout]
    assert_equal 10, opts[:retry_delay]
  end

  # A zero or negative wait is not a tuning choice: it fails every call it
  # guards, so the bad option is named rather than passed through.
  def test_a_zero_or_negative_number_is_refused
    [{ hyperv_operation_timeout: 0 },
     { hyperv_retry_delay: -5 }].each do |option|
      error = assert_raises(ArgumentError) do
        opts_for('http://hyperv.example:5985/wsman', **option)
      end
      assert_includes error.message, 'must be positive'
      assert_includes error.message, option.keys.first.to_s
    end
  end

  # Long-operation variants belong to the client, not the shell execution
  # collaborator. The public close seam must drop them so a later request builds
  # a fresh variant instead of inheriting stale timeout settings.
  def test_public_close_clears_long_operation_connections
    client = OfflineClient.new(hyperv_endpoint: 'http://hyperv.example:5985/wsman',
                               hyperv_username: 'test', hyperv_password: 'test')
    first = client.winrm_connection(operation_timeout: 120)

    assert_same first, client.winrm_connection(operation_timeout: 120)

    client.close

    second = client.winrm_connection(operation_timeout: 120)

    refute_same first, second
  end

  # ---------------------------------------------------------------- discovery
  #
  # A brand new connection asked the machine its own name and its DNS name in
  # two separate shell runs - a command and a receive apiece, each one round
  # trip its own on the wire - before it could answer anything else. Both names
  # come off the same $env:computerName, so they are asked together now.
  # the contract keeps the single call and separates the ARMS: the resolution rides
  # inside its own try, so a machine whose own name does not resolve answers
  # the FQDN empty and still prints the short name it reads first.

  def discovery_client(stdout)
    client = OfflineClient.new(
      hyperv_endpoint: 'http://hyperv.example:5985/wsman',
      hyperv_username: 'test',
      hyperv_password: 'test'
    )
    calls = []
    client.define_singleton_method(:run_cmd) do |cmd, **_options|
      calls << cmd
      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(stdout, '', 0)
    end
    [client, calls]
  end

  def test_both_host_names_come_back_in_one_call
    client, calls = discovery_client("HYPERV-01; hyperv-01.example.com\r\n")

    hostname, fqdn = client.send(:discover_host_names, 'hyperv-01.example.com')

    assert_equal 1, calls.size, 'one call for the two names, not two'
    assert_equal 'hyperv-01', hostname
    assert_equal 'hyperv-01.example.com', fqdn
  end

  # A machine whose name does not resolve keeps the short name and nothing
  # more: the connection is still usable by the name it was made with, and a
  # blank must not become a key @connections can answer on
  def test_a_host_that_reports_no_fully_qualified_name_yields_no_fqdn
    client, = discovery_client("HYPERV-01; \r\n")

    hostname, fqdn = client.send(:discover_host_names, 'hyperv-01')

    assert_equal 'hyperv-01', hostname
    assert_nil fqdn
  end

  def test_an_answer_of_nothing_yields_nothing
    client, = discovery_client('')

    hostname, fqdn = client.send(:discover_host_names, 'hyperv-01')

    assert_nil hostname
    assert_nil fqdn
  end

  # the contract (review observation 2): the resolution used to ride BARE in the
  # script, so a machine whose own name does not resolve threw and the throw
  # took BOTH names down - losing the short-name alias an IP/CNAME endpoint
  # needs most. The resolution now rides inside its own try.
  def test_the_resolution_arm_rides_in_a_try
    client, calls = discovery_client("NODE1; node1.lab.example\r\n")
    client.send(:discover_host_names, 'hyperv.example')

    script = calls.first

    assert_match(/try\s*\{/, script)
    assert_match(/GetHostByName/, script)
    assert_match(/\}\s*catch\s*\{/, script)
    assert_match(/catch\s*\{\s*\$fogFq\s*=\s*['"]{2}\s*\}/, script,
                 'the catch must land an EMPTY FQDN arm, not rethrow')

    # the single GetHostByName is the resolution, and it sits between try and catch
    inside = script[/try\s*\{(.*)\}\s*catch/m, 1].to_s

    assert_includes inside, 'GetHostByName'
    assert_equal 1, script.scan('GetHostByName').size, 'exactly the resolution is guarded'
  end

  # The short name is emitted AFTER the catch, so the answer no longer stands
  # or falls on GetHostByName: the machine's real degraded output ("short; ")
  # keeps the short name and answers no FQDN.
  def test_the_short_name_is_answered_outside_the_resolution_arm
    client, calls = discovery_client("NODE1; \r\n")
    hostname, fqdn = client.send(:discover_host_names, 'hyperv.example')

    script = calls.first
    assignment = script.index('$fogShort = $env:computerName')
    emit = script.rindex('$fogShort')
    catch_at = script.index('catch')

    refute_nil assignment, 'the short name is read off $env:computerName'
    refute_nil emit
    assert_operator emit, :>, catch_at, 'the short name is emitted after the catch, not inside the guarded arm'
    assert_equal 'node1', hostname
    assert_nil fqdn
  end
  # rubocop:enable Minitest/MultipleAssertions

  # A machine whose own name does not resolve answers it inside the script now
  # (the tests above). What still lands here is the CALL itself dying - shell,
  # transport - before any arm could answer. The names are an optimisation the
  # connection does not need to stand, and the call was made after the
  # endpoint's own name was registered, so a host whose answer cannot be read
  # loses the aliases and not the connection
  def test_a_dead_discovery_call_yields_nothing
    client, = discovery_client('')
    client.define_singleton_method(:run_cmd) do |*_args, **_opts|
      raise 'WSMAN: the shell did not answer'
    end

    hostname, fqdn = client.send(:discover_host_names, 'hyperv-01')

    assert_nil hostname
    assert_nil fqdn
  end

  # the contract (the caller side of review F11): a caller asking "is this node
  # name the machine behind this client?" is only as good as the names it
  # has, and matched as a node name, the URL host of 192.0.2.5 reduces to
  # its first label, '10'. The endpoint ANSWERS its own names on the
  # client's first ask that needs them — it answers what it learned, as
  # one frozen list, so the identity rule can use the names the machine
  # reported for itself. A client that never learned a name answers []
  # and the caller degrades to the URL: never an error, never a guess.

  # A Real client over the REAL connect (this is the connect under test):
  # every wire answer, discovery included, is canned on the class so the
  # connect that initialize runs can complete without a wire. Discovery
  # is no longer part of connect: it rides the first read that needs the
  # endpoint's names. The stub answers any run_cmd, so a future extra one
  # would be absorbed here silently and would need its own pin.
  class CannedWireClient < Fog::Hyperv::Compute::Real
    class << self
      attr_accessor :discovery_stdout
      attr_writer :discovery_raises

      def discovery_raises?
        @discovery_raises ? true : false
      end
    end

    def run_cmd(*_args, **_opts)
      raise 'WSMAN: the shell did not answer' if self.class.discovery_raises?

      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(self.class.discovery_stdout.to_s, '', 0)
    end
  end

  def canned_client(stdout: '', raises: false)
    CannedWireClient.discovery_stdout = stdout
    CannedWireClient.discovery_raises = raises
    CannedWireClient.new(
      hyperv_endpoint: 'http://hyperv.example:5985/wsman',
      hyperv_username: 'test',
      hyperv_password: 'test'
    )
  end

  def test_the_client_answers_the_names_the_endpoint_reported_for_itself
    client = canned_client(stdout: "HYPERV-01; hyperv-01.example.com\r\n")

    assert_equal ['hyperv-01', 'hyperv-01.example.com'], client.local_host_names
    assert_predicate client.local_host_names, :frozen?, 'the answer is the connection\'s, not the caller\'s to edit'
  end

  def test_a_client_that_learned_no_names_answers_the_empty_list
    client = canned_client(raises: true)

    assert_equal [], client.local_host_names
    assert_predicate client.local_host_names, :frozen?
  end

  def test_a_name_the_machine_reported_twice_is_answered_once
    # A workgroup host answers the same name for both questions; the list
    # is names, not answer slots.
    client = canned_client(stdout: "HYPERV-01; HYPERV-01\r\n")

    assert_equal ['hyperv-01'], client.local_host_names
  end

  private

  def opts_for(endpoint, **options)
    client = OfflineClient.new(hyperv_endpoint: endpoint, hyperv_username: 'test',
                               hyperv_password: 'test', **options)
    client.send(:winrm_connection_opts, endpoint)
  end

  # A client that records the endpoints it would connect to instead of connecting,
  # and resolves a short node name without asking a host to do it
  def offline_client(endpoint, endpoints)
    client = OfflineClient.new(
      hyperv_endpoint: endpoint,
      hyperv_username: 'test',
      hyperv_password: 'test'
    )
    # the client's own initialize calls connect, before this recorder exists
    client.define_singleton_method(:connect) do |ep = nil|
      endpoints << ep
      nil
    end
    client.define_singleton_method(:run_cmd) do |*_args, **_opts|
      { host_name: 'node2.example' }
    end
    client
  end
end
