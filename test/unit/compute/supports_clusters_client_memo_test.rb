# frozen_string_literal: true

require 'test_helper'
require 'winrm'

# the contract: Real#supports_clusters?
# is a live root/mscluster WQL round trip. The model memos keep it off
# steady-state model calls, but every cold model's FIRST cluster question still
# paid it — and the cold path paid it twice, because cluster_queriable? probes
# and then cluster_role's own askable-guard probes again before the role read.
# The plugin's stand-alone destroy gate asks on every destroy attempt on an
# endpoint that can never answer yes. A host's cluster membership does not
# change underneath a live client session any more than its reported identity
# does (the connection's own host-name set is already trusted for the whole
# connection lifetime — the contract), so this client answers the question once and
# remembers, true and false alike. What remembering means on purpose: a host
# that joins or leaves a cluster while a client is alive keeps the answer it
# gave — rebuilding the compute resource's connection (the operator action
# that already refreshes everything else about the endpoint) starts a client
# that re-asks. Mock deliberately does NOT memoize: its answer is a fixture
# read, not a dial, and the mock-based suites  redefine
# the method to model gate flips, which a memo would only make stale for free.
class UnitSupportsClustersClientMemoTest < Minitest::Test
  GUID = '2c60b75f-6437-4b39-b156-a90538413c1b'

  # The OfflineClient shape this fork established (connect dials nothing), with
  # run_wql replaced by the probe counter: the method under test is the real
  # Real#supports_clusters?, and what a test asserts about is how many times it
  # sent its query over the wire.
  class ProbeCountingClient < Fog::Hyperv::Compute::Real
    attr_reader :wql_calls
    attr_accessor :wql_answer

    def initialize(options)
      @wql_calls = []
      @wql_answer = :rows
      super
    end

    private

    def connect(_endpoint = nil)
      @connection = Struct.new(:logger).new(Struct.new(:level).new(nil))
    end

    def run_wql(query, _namespace: 'root/virtualization/v2', **_where)
      @wql_calls << [query, _namespace]
      case @wql_answer
      when :rows then { name: 'Cluster Group' }
      when :empty then {}
      when :no_cluster
        output = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(
          '', "[WSMAN ERROR CODE: 1359]: <f:WSManFault Code='1359'>The cluster is unavailable</f:WSManFault>", 1
        )
        raise Fog::Hyperv::Errors::PSError.new(output, 'mscluster read refused')
      when Integer
        raise WinRM::WinRMWMIError.new(wmi_error(@wql_answer), '2150858752')
      when :transient
        raise Errno::ECONNRESET, 'Connection reset by peer'
      when :denied
        output = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('', 'WSMAN: access denied', 1)
        raise Fog::Hyperv::Errors::PSError.new(output, 'mscluster read refused')
      else
        output = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('', 'WSMAN: invalid namespace', 1)
        raise Fog::Hyperv::Errors::PSError.new(output, 'mscluster read refused')
      end
    end

    # As Windows Server 2025 without the clustering feature answers.
    def wmi_error(status)
      "<p:MSFT_WmiError b:IsCIM_Error='true'>" \
        "<p:CIMStatusCode xsi:type='cim:cimUnsignedInt'>#{status}</p:CIMStatusCode>" \
        "<p:CIMStatusCodeDescription xsi:nil='true' xsi:type='cim:cimString'/>" \
        "<p:Message xsi:type='cim:cimString'>The WS-Management service cannot process the request. " \
        'The CIM namespace root/mscluster is invalid. </p:Message>'
    end
  end

  def setup
    @client = ProbeCountingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  def mscluster_probes(client = @client)
    client.wql_calls.count { |(_query, namespace)| namespace == 'root/mscluster' }
  end

  # --- new behaviour (red on base) -------------------------------------------------

  # The cold-model win: the first cluster question of a client session dials,
  # the second does not. Base re-ran the query on every call — this is the
  # round trip every fresh model's classification paid.
  def test_a_second_cluster_question_on_the_same_client_dials_once
    assert_same true, @client.supports_clusters?

    assert_same true, @client.supports_clusters?
    assert_equal 1, mscluster_probes, 'the remembered answer is not a second round trip'
  end

  # The destroy-gate win, and the half of the memo a true-only cache would
  # miss: the stand-alone endpoint that answers no (its root/mscluster does
  # not even exist — the read refuses) is remembered as no too. The plugin's
  # stand-alone destroy path asks on EVERY attempt; each refused probe is a
  # command round trip (~3-5 s of wire time at this fork's established
  # satellite budget) the memo erases
  # after the first.
  def test_a_standalone_host_is_not_asked_twice_either
    @client.wql_answer = :refused

    assert_same false, @client.supports_clusters?
    assert_same false, @client.supports_clusters?
    assert_equal 1, mscluster_probes, 'the no answer rides the same memo — the destroy-gate probe count'
  end

  # On a host with failover-cluster roles installed but never joined,
  # root/mscluster EXISTS and answers the query with nothing at all.
  # A joined host always carries at least one resource group, so an answered-
  # empty is the machine's confident no — it must earn the memo, and the
  # "could not tell" must never be memoised the way an empty once was.
  def test_an_answered_empty_is_a_confident_no_that_rides_the_memo
    @client.wql_answer = :empty

    assert_same false, @client.supports_clusters?, 'an answered-empty query is a no, not an unknown'
    assert_same false, @client.supports_clusters?
    assert_equal 1, mscluster_probes, 'the confident no is asked once'
  end

  # The refusal this fork's own stand-alone host states: WSMAN
  # 1359, the cluster service's standing "no cluster exists here". The machine
  # itself said it, so it earns the memo exactly like a missing namespace.
  def test_the_no_cluster_exists_refusal_is_a_confident_no_that_rides_the_memo
    @client.wql_answer = :no_cluster

    assert_same false, @client.supports_clusters?, '1359 is the machine stating there is no cluster'
    assert_same false, @client.supports_clusters?
    assert_equal 1, mscluster_probes, 'the standing refusal is asked once'
  end

  # 3 is an unknown namespace, 5 an unknown class: the host has no clustering feature.
  def test_a_host_without_the_clustering_feature_is_a_confident_no
    [3, 5].each do |status|
      client = ProbeCountingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
      client.wql_answer = status

      assert_same false, client.supports_clusters?, "CIM status #{status}"
      assert_same false, client.supports_clusters?
      assert_equal 1, mscluster_probes(client)
    end
  end

  # 1 is a general failure and 2 is access denied: neither says that there is no cluster.
  def test_another_cim_failure_stays_could_not_tell
    [1, 2].each do |status|
      @client.wql_answer = status

      assert_nil @client.supports_clusters?, "CIM status #{status}"
    end
  end

  # The double-probe: a COLD model's first live cluster
  # question (#clustered?) asks cluster_queriable? (probe) and then
  # cluster_role's askable-guard (probe again) before any role read. With the client memo the second ask
  # hits the remembered answer, so the cold path pays ONE mscluster dial —
  # the role read itself (Server#cluster_role dials
  # service.cluster_virtual_machine_roles.get(vm_id:)) is a different request
  # and is untouched, counted through the collection stand-in below.
  def test_the_cold_cluster_question_asks_the_host_once_not_twice
    role_asks = { n: 0 }
    roles = Object.new
    roles.define_singleton_method(:get) do |_options = {}|
      role_asks[:n] += 1
      nil
    end
    @client.define_singleton_method(:cluster_virtual_machine_roles) { roles }
    server = Fog::Hyperv::Compute::Server.new(service: @client, id: GUID, name: 'vm1', computer_name: 'NODE1')

    refute_predicate server, :clustered?
    assert_equal 1, mscluster_probes, 'base dialled twice here: guard + askable-guard'
    assert_equal 1, role_asks[:n]
  end

  # The accepted staleness, pinned so it is a decision and not an accident:
  # an endpoint that joins a cluster mid-session keeps the earlier no for this
  # client's life. Nothing in this gem watches for the join; a fresh client
  # (compute-resource reconnect) is the re-ask, the same way the connection's
  # identity facts behave.
  def test_the_memo_holds_across_a_cluster_that_forms_underneath_the_client
    @client.wql_answer = :refused

    assert_same false, @client.supports_clusters?

    @client.wql_answer = :rows

    assert_same false, @client.supports_clusters?, 'the remembered answer outlives the flip — by design'
    assert_equal 1, mscluster_probes
  end

  # --- pins: behaviour that must not change (green on both trees) ------------------

  # A transport failure is the LINK refusing, not the machine: it answers nil
  # (indeterminate) and earns no memo, so the next call re-asks rather than
  # holding "no cluster" for the whole session after a drop that cleared
  # seconds later. An answer that then arrives is the remembered one.
  def test_a_transport_failure_answers_nil_and_is_asked_again_instead_of_memoized
    @client.wql_answer = :transient

    assert_nil @client.supports_clusters?, 'a flap is indeterminate, not a no'

    @client.wql_answer = :rows

    assert_same true, @client.supports_clusters?, 'the link cleared, so the re-ask answers'
    assert_equal 2, mscluster_probes, 'the transport failure earned no memo'
  end

  # An error that states neither the machine's standing answer (no namespace,
  # no class) nor a transport failure is indeterminate too: it answers nil and
  # re-asks. Only refusals the machine itself worded are remembered.
  def test_an_unrecognized_refusal_answers_nil_and_is_asked_again
    @client.wql_answer = :denied

    assert_nil @client.supports_clusters?
    assert_nil @client.supports_clusters?
    assert_equal 2, mscluster_probes, 'access denied says nothing about namespace membership'
  end

  # The one call that IS made still asks exactly the query in the
  # exact namespace — the memo must not change what is asked, only how
  # often.
  def test_the_first_cluster_question_asks_the_exact_query_in_the_exact_namespace
    assert_same true, @client.supports_clusters?

    assert_equal [['SELECT Name FROM MSCluster_ResourceGroup', 'root/mscluster']], @client.wql_calls
  end

  # The refusal still reads as no on the FIRST call (fail-closed), still
  # exactly one probe: the memo adds memory, not caution.
  def test_a_refused_first_answer_is_still_false_and_still_asks_once
    @client.wql_answer = :refused

    assert_same false, @client.supports_clusters?
    assert_equal 1, mscluster_probes
  end

  # Mock is not memoized: it answers from its fixtures fresh every ask. Its
  # answer costs no wire, and the mock-based suites redefine the method to
  # model gate flips mid-test — a memo there buys nothing and could stale a
  # redefinition. Green on base (no memo) and on branch (memo is Real-only).
  def test_the_mock_client_answers_from_its_fixtures_every_time_it_is_asked
    Fog.mock!
    mock_client = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')
    asks = { n: 0 }
    mock_client.define_singleton_method(:supports_clusters?) do
      asks[:n] += 1
      super()
    end

    assert_same true, mock_client.supports_clusters?
    assert_same true, mock_client.supports_clusters?
    assert_equal 2, asks[:n], 'Mock re-reads its fixture per ask — the memo lives on Real only'
  ensure
    Fog.unmock!
  end
end
