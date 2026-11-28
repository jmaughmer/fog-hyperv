# frozen_string_literal: true

require 'test_helper'

class UnitServerTest < Minitest::Test
  def setup
    Fog.mock!
    @client = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')
  end

  def teardown
    Fog.unmock!
  end

  def test_vm_status
    server = @client.servers.first

    assert_equal 'mockvm1', server.name
    assert_equal :Off, server.state
    assert_equal :Ok, server.primary_operational_status.to_s.to_sym

    server = @client.servers[1]

    assert_equal 'mockvm2', server.name
    assert_equal :Running, server.state
    assert_equal :Ok, server.primary_operational_status.to_s.to_sym
  end

  # A Server built with no payload at all answers nil: that is what tells a
  # caller the cluster question was never asked, as opposed to answered.
  def test_a_fresh_server_reads_the_cluster_question_as_unknown
    assert_nil Fog::Hyperv::Compute::Server.new.is_clustered
  end

  # ApplyingSnapshot is 32_769 in the snapshot status family (the codes are
  # contiguous). The fork shipped 23_769, so a machine actually applying a
  # snapshot decoded to the unknown code instead of the symbol.
  # The family is only right when it is contiguous, so it is pinned whole.
  # rubocop:disable-next Minitest/MultipleAssertions
  def test_the_snapshot_status_codes_match_the_cim_family
    enum = Fog::Hyperv::Compute::Server::VM_STATUS_ENUM_VALUES

    assert_equal 32_768, enum[:CreatingSnapshot]
    assert_equal 32_769, enum[:ApplyingSnapshot]
    assert_equal 32_770, enum[:DeletingSnapshot]
    assert_equal 32_771, enum[:WaitingToStart]
    assert_equal 32_772, enum[:MergingDisks]
  end

  # A clustered machine's owner is the role's OwnerNode, not the node it happened to
  # be read from: the fixtures put mockvm2 on mock-node2. The role is found by the
  # machine's GUID, because the real role group is named after the machine, not by a
  # name this side can construct.
  def test_a_clustered_machine_knows_the_node_that_owns_it
    server = @client.servers.get('mockvm2')

    assert_predicate server, :clustered?
    assert_equal 'Virtual Machine mockvm2', server.cluster_role.name
    assert_equal 'mock-node2', server.owner_node
  end

  # The GUID the lookup ran on answers under both names: virtual_machine_id,
  # the attribute the model and the plugin read — the one key the role read
  # renders — and vm_id, the cmdlet's spelling, answered by the model's reader
  # from whichever key the payload carried.
  def test_the_role_carries_the_machine_guid_under_both_names
    role = @client.servers.get('mockvm2').cluster_role

    assert_equal '20ff7fe3-fd54-425c-aa97-fbf3c2e7a868', role.vm_id
    assert_equal '20ff7fe3-fd54-425c-aa97-fbf3c2e7a868', role.virtual_machine_id
  end

  # A machine the cluster answers no role for: nothing raises on the way to the
  # answer, and the answer is quiet. The cluster flag rides the read that
  # built the model — the mockvm9 fixture no read built carries no flag, and
  # the reader refuses to invent one; the flag is exactly what a real read
  # carried, Get-VM's own false included, as the mockvm1 side of this shows.
  # rubocop:disable-next Minitest/MultipleAssertions
  def test_a_machine_that_is_not_clustered_says_so
    server = Fog::Hyperv::Compute::Server.new(
      service: @client,
      id: '2c60b75f-6437-4b39-b156-a90538413c1b',
      name: 'mockvm9',
      computer_name: 'MOCK-HOST'
    )

    assert_nil server.cluster_role
    refute_predicate server, :clustered?
    assert_nil server.is_clustered

    assert_same false, @client.servers.get('mockvm1').is_clustered
  end

  # Without a role there is nothing newer than the payload to answer from, and
  # that is right: the machine has not been moving.
  def test_a_machine_without_a_role_answers_with_the_node_it_was_read_from
    server = Fog::Hyperv::Compute::Server.new(
      service: @client,
      id: '2c60b75f-6437-4b39-b156-a90538413c1b',
      name: 'mockvm9',
      computer_name: 'MOCK-HOST'
    )

    assert_equal 'MOCK-HOST', server.owner_node
  end

  # A machine with no id cannot be asked about at all: the role answer is nil
  # (unknown), not false, because false licenses disk removal — and a model no
  # read built carries no payload flag either.
  def test_a_machine_with_no_id_cannot_be_asked
    server = Fog::Hyperv::Compute::Server.new(service: @client, name: 'mockvm9', computer_name: 'MOCK-HOST')

    assert_nil server.cluster_role
    assert_nil server.is_clustered
    assert_equal 'MOCK-HOST', server.owner_node
  end

  # The cluster flag is the payload's; the role is the cluster's live answer —
  # and the fixtures make the two disagree for mockvm2, whose read came from a
  # node whose Get-VM says false while the cluster holds a role for it. That is
  # why destructive gates ask the live question: #clustered? and #cluster_role
  # beat a stale payload, and #owner_node comes from the role.
  def test_the_cluster_flag_is_the_payloads_and_the_role_is_live
    server = @client.servers.get('mockvm2')

    assert_same false, server.is_clustered
    assert_predicate server, :clustered?
    assert_equal 'mock-node2', server.owner_node
  end

  # The role answer is memoised with the nil, or every call would ask again;
  # the role, the owner built from it, and the live predicate all settle on
  # one ask.
  def test_the_cluster_role_is_only_asked_for_once
    server = Fog::Hyperv::Compute::Server.new(
      service: @client,
      id: '2c60b75f-6437-4b39-b156-a90538413c1b',
      name: 'mockvm9',
      computer_name: 'MOCK-HOST'
    )
    asks = 0
    @client.define_singleton_method(:cluster_virtual_machine_roles) do
      asks += 1
      Fog::Hyperv::Compute::ClusterVirtualMachineRoles.new(service: self)
    end

    assert_nil server.cluster_role
    assert_equal 'MOCK-HOST', server.owner_node
    assert_equal 1, asks
  end

  # "Could not tell" is not "no role": a read that fails for a state outside the
  # measured answers raises through, and neither clustered? nor is_clustered
  # flatten it into an answer. This is the guarantee the plugin's destroy gate is
  # built on.
  def test_a_refused_cluster_read_raises_rather_than_answering
    server = Fog::Hyperv::Compute::Server.new(
      service: @client,
      id: '2c60b75f-6437-4b39-b156-a90538413c1b',
      name: 'mockvm9',
      computer_name: 'MOCK-HOST'
    )
    output = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('', "Get-Cluster :\n+ FullyQualifiedErrorId : Boom\r\n", 1)
    @client.define_singleton_method(:get_cluster_virtual_machine_role) do |_options = {}|
      raise Fog::Hyperv::Errors::PSError.new(output, 'cluster read refused')
    end

    assert_raises(Fog::Hyperv::Errors::PSError) { server.cluster_role }
    assert_raises(Fog::Hyperv::Errors::PSError) { server.clustered? }
    # The payload's flag answers without asking: this reader cannot raise.
    assert_nil server.is_clustered
  end
end
