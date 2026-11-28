# frozen_string_literal: true

require 'test_helper'

# The lifetime of the Server model's cluster answers.
#
# #is_clustered is the payload's flag now (review F5): the reader answers the
# IsClustered the Get-VM payload carried, zero wire, so a listing can walk it
# per machine without a WinRM storm. The live question — #cluster_role, and
# the #clustered? that reads it — is what this suite governs: WHO may pay for
# it and WHEN it is re-asked. Before the memo work the guard that decides
# whether the cluster question can be asked ran before the memo check, so
# every call dialled root/mscluster over WinRM even when the answer had been
# given seconds ago, and #reload refreshed the payload while leaving
# @cluster_role in place — a model held across a live migration re-merged the
# machine's data and still answered the OLD owner_node, the exact staleness
# #owner_node exists to avoid.
#
# The contract now: the first live call asks the role once (the capability
# gate still ASKS twice on the cold path, but since FOG-36 a Real client
# answers the second ask from its own memo — and on the Mock these tests run
# on, an ask is a fixture read either way), every later call on a model that
# holds an answer is free, and #reload is the one thing that makes the model
# re-ask. A gate that flips AFTER an answer was given (the endpoint stops
# answering cluster questions) does not erase the answer — it was the
# endpoint's real answer while the endpoint could give it.
class UnitServerClusterMemoTest < Minitest::Test
  GUID = '2c60b75f-6437-4b39-b156-a90538413c1b'
  CLUSTERED_GUID = '20ff7fe3-fd54-425c-aa97-fbf3c2e7a868'

  def setup
    Fog.mock!
    @client = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')
  end

  def teardown
    Fog.unmock!
  end

  def plain_server
    Fog::Hyperv::Compute::Server.new(
      service: @client,
      id: GUID,
      name: 'mockvm9',
      computer_name: 'MOCK-HOST'
    )
  end

  # Counts endpoint probes for the rest of the test. Mock#supports_clusters?
  # answers from the get_cluster fixture instead of dialling — the stand-in
  # this fork gives the WQL probe a Real client pays over the wire. The count
  # is of ASKS: on a Real client of this build the first ask per session is
  # the one dial (FOG-36 memoises the answer), and on these Mocks every ask
  # re-reads the fixture, so a model-level memo pin measured here counts the
  # model's asks, exactly what this suite has always pinned.
  def probe_counter
    counter = { n: 0 }
    @client.define_singleton_method(:supports_clusters?) do
      counter[:n] += 1
      super()
    end
    counter
  end

  # -- the page-cost fix, in its final shape -----------------------------------

  # The cluster flag is the payload: reading it — per machine, on every page
  # refresh — dials nothing, first call included. The live role answer is
  # asked once per model and memoised, the negative included.
  def test_the_flag_reader_never_dials_and_the_role_answer_is_asked_once
    # rubocop:disable Minitest/MultipleAssertions
    server = plain_server
    counter = probe_counter

    assert_nil server.is_clustered # a model no read built carries no flag
    server.attributes[:is_clustered] = false

    assert_same false, server.is_clustered
    assert_same false, server.is_clustered
    assert_equal 0, counter[:n], 'the payload reader asks nothing, ever'

    assert_nil server.cluster_role
    counter[:n] = 0

    assert_nil server.cluster_role
    refute_predicate server, :clustered?
    assert_equal 0, counter[:n], 'the role answer is memoised'
    # rubocop:enable Minitest/MultipleAssertions
  end

  # The staleness fix: #reload re-asks the cluster role. A model held across a
  # failover must answer the node the cluster names NOW, not the node the role
  # was read from before the move — re-merged payload or not.
  def test_reload_re_asks_the_cluster_role
    # rubocop:disable Minitest/MultipleAssertions
    vm = @client.servers.get('mockvm2')

    assert_equal 'mock-node2', vm.owner_node # the fixture's owner

    moved = {
      name: 'Virtual Machine mockvm2',
      owner_node: 'mock-node3',
      vm_id: CLUSTERED_GUID,
      virtual_machine_id: CLUSTERED_GUID
    }
    role_asks = { n: 0 }
    @client.define_singleton_method(:get_cluster_virtual_machine_role) do |_options = {}|
      role_asks[:n] += 1
      moved
    end

    assert vm.reload
    # The reload itself only re-reads the payload; the role re-ask happens
    # at the next cluster question the model is asked.
    assert_equal 'mock-node3', vm.owner_node
    assert_equal 1, role_asks[:n]
    # rubocop:enable Minitest/MultipleAssertions
  end

  # An answer the endpoint gave stays the model's answer until reload, even if
  # the endpoint would not answer a NEW question that way. The payload's flag
  # is no gate's answer at all — the fixture's false rides while the memoised
  # role, and the live predicate built from it, ride the cluster's earlier yes.
  def test_a_memoised_role_survives_the_gate_flipping_afterwards
    # rubocop:disable Minitest/MultipleAssertions
    vm = @client.servers.get('mockvm2')

    assert_predicate vm, :clustered?

    @client.define_singleton_method(:supports_clusters?) { false }

    assert_predicate vm, :clustered?
    assert_equal 'mock-node2', vm.owner_node
    assert_same false, vm.is_clustered # the payload's flag, gate or no gate
    # rubocop:enable Minitest/MultipleAssertions
  end

  # A reload that finds NOTHING still re-asks: the memo is dropped before
  # the payload read, so a failed reload (the machine could not be read)
  # does not leave a stale cluster answer standing either.
  def test_a_reload_that_finds_nothing_still_re_asks
    # rubocop:disable Minitest/MultipleAssertions
    vm = @client.servers.get('mockvm2')

    assert_equal 'mock-node2', vm.owner_node # the fixture's owner

    moved = {
      name: 'Virtual Machine mockvm2',
      owner_node: 'mock-node3',
      vm_id: CLUSTERED_GUID,
      virtual_machine_id: CLUSTERED_GUID
    }
    role_asks = { n: 0 }
    @client.define_singleton_method(:get_vm) { |_options = {}| nil }
    @client.define_singleton_method(:get_cluster_virtual_machine_role) do |_options = {}|
      role_asks[:n] += 1
      moved
    end

    assert_nil vm.reload # the payload read found nothing...
    assert_equal 'mock-node3', vm.cluster_role.owner_node # ...but the answer was dropped anyway
    assert_predicate vm, :clustered? # rides the same fresh read, asks no more
    assert_equal 1, role_asks[:n]
    # rubocop:enable Minitest/MultipleAssertions
  end

  # -- pins: behaviour this suite must not lose ---------------------------------

  # "Could not tell" is still not an answer: a refused role read propagates on
  # every call and is never memoised as true, false, or nil.
  def test_an_error_is_still_not_an_answer
    server = plain_server
    output = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('', "Get-Cluster :\n+ FullyQualifiedErrorId : Boom\r\n", 1)
    @client.define_singleton_method(:get_cluster_virtual_machine_role) do |_options = {}|
      raise Fog::Hyperv::Errors::PSError.new(output, 'cluster read refused')
    end

    assert_raises(Fog::Hyperv::Errors::PSError) { server.cluster_role }
    assert_raises(Fog::Hyperv::Errors::PSError) { server.clustered? }
  end

  # A machine with no id has nothing to ask — nil, and nothing dialled; once
  # an id arrives the question goes out.
  def test_no_id_asks_nothing_and_a_later_id_is_still_asked
    # rubocop:disable Minitest/MultipleAssertions
    server = Fog::Hyperv::Compute::Server.new(service: @client, name: 'mockvm9', computer_name: 'MOCK-HOST')
    counter = probe_counter

    assert_nil server.cluster_role
    assert_equal 0, counter[:n]

    server.id = GUID

    assert_nil server.cluster_role # the fixture answers no role — but it ASKED
    assert_operator counter[:n], :>=, 1
    # rubocop:enable Minitest/MultipleAssertions
  end
end
