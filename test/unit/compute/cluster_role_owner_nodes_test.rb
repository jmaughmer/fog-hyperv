# frozen_string_literal: true

require 'test_helper'

require 'fog/json'
require_relative '../../support/recording_client'

# the cluster's preferred owners for a role — the nodes it PREFERS
# to run the machine on — make the same trip into the role read as # failback properties did, so the VM detail page can show what Failover
# Cluster Manager's Owners tab shows without a second round trip.
#
# The fixture's story was overturned by the real cmdlet shapes: PreferredNodeNames is NOT a
# ClusterGroup property (it answers $null); the cmdlet is
# Get-ClusterOwnerNode -Group, whose objects carry ClusterObject + OwnerNodes
# (not the documented Group/Owners); the bare unfiltered call answers nothing
# at all, so every group must be asked individually;
# and the UNSET state reads back [] — the cluster's positive "no restricted
# list, any node may own" answer. A failed per-group owner read therefore
# stays $null: display must never claim "no restriction" from a read that
# failed, the same refusal-not-guessing rule every other field follows.
class UnitClusterRoleOwnerNodesTest < Minitest::Test
  GUID = 'e8f37f42-5b1a-4c2d-9e6f-0a1b2c3d4e5f'
  MOCKVM1 = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  MOCKVM2 = '20ff7fe3-fd54-425c-aa97-fbf3c2e7a868'

  def setup
    Fog.mock!
    @client = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')
  end

  def teardown
    Fog.unmock!
  end

  def subject
    Fog::Hyperv::Utils::ClusterRole
  end

  def envelope(rows:, cluster_name: 'mock-cluster')
    Fog::JSON.encode(clusterName: cluster_name, miss: '', roles: rows)
  end

  def row(**extra)
    { name: 'role-vm', groupType: 'VirtualMachine', virtualMachineId: GUID, ownerNode: 'node2',
      state: 2, priority: 0 }.merge(extra)
  end

  # -- the read script grows the owner list ------------------------------------

  # The transport settings the shell already applies are not restated in
  # the owners write, and the one preference it sets is scoped inside the
  # script-block call so it never leaks into the reused runspace's global scope
  # — a leaked preference would change what a later request on the same
  # runspace hears on its warning stream.
  def test_the_owner_nodes_script_silences_warnings_scoped_and_repeats_no_shell_settings
    script = Fog::Hyperv::Utils::ClusterRoleOwners.build_owner_nodes_script(id: GUID, owner_nodes: %w[node1])

    refute_includes script, "$ErrorActionPreference = 'Stop'"
    assert_includes script, '& {', 'the body rides inside a script-block call'
    warning_line = script.lines.find { |line| line.include?("$WarningPreference = 'SilentlyContinue'") }

    assert warning_line, 'the script must silence the CredSSP warning notice'
    block = script[script.index('& {')..script.rindex('}').to_i]

    assert_includes block, warning_line.strip, 'the preference is scoped inside the block, not the global scope'
  end

  # The source is Get-ClusterOwnerNode -Group, per
  # group, because the bare call answers nothing and the group object carries
  # no PreferredNodeNames to read off. The projected string is the node's
  # .Name — the one member of a ClusterNode that names it as the cluster
  # names nodes everywhere else.
  def test_the_read_script_asks_each_group_for_its_owner_nodes
    script = subject.build_read_script(vm_id: GUID)

    assert_includes script, 'Get-ClusterOwnerNode -Group $group',
                    'the per-group cmdlet is the source, not the null group property'
    assert_includes script, 'OwnerNodes',
                    'this build answers OwnerNodes, not the documented Owners pair'
    assert_includes script, '[string]$_.Name',
                    'the readable name is the ClusterNode Name, projected to string'
    assert_includes script, 'preferredNodeNames = $preferredOwners'
  end

  # The unset [] is a POSITIVE answer ("any node may own"), so a failed read
  # must not arrive as []: the variable starts null and the catch restores
  # null, and the two $null assignments are what keeps those two answers
  # distinguishable at the far end.
  def test_a_failed_owner_read_stays_unknown_and_never_becomes_unset
    script = subject.build_read_script(vm_id: GUID)

    assert_equal 2, script.scan('$preferredOwners = $null').size,
                 'null initialization and null catch: unknown must not collapse into the unset []'
  end

  # -- include_owners: false skips the saved RTT ---------------------------------

  # The Index lane's read never shows the owners column: the skip composes a
  # script that never asks Get-ClusterOwnerNode per group, and the rows answer
  # [] — "not asked", a third state that is neither the restricted list nor
  # the failed read's nil.
  def test_an_owners_skipped_read_never_asks_the_owner_cmdlet
    script = subject.build_read_script(vm_id: GUID, include_owners: false)

    refute_includes script, 'Get-ClusterOwnerNode',
                    'the skipped read must not spend the saved RTT on the owner cmdlet'
    assert_includes script, '$preferredOwners = @()',
                    'the skipped read answers the empty array — not asked, not failed'
  end

  def test_the_default_read_still_asks_for_owners
    script = subject.build_read_script(vm_id: GUID)

    assert_includes script, 'Get-ClusterOwnerNode -Group $group'
    refute_includes script, '$preferredOwners = @()'
  end

  # The request accepts the key (it is on the allowlist) and routes it to the
  # composer: the skip rides the wire, not just the builder.
  def test_the_request_routes_include_owners_to_the_script
    client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test'
    )
    client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(
      envelope(rows: [row(preferredNodeNames: [])]), '', 0
    )

    role = client.get_cluster_virtual_machine_role(vm_id: GUID, include_owners: false)
    script = client.recorded_shells.last[1]

    refute_includes script, 'Get-ClusterOwnerNode', 'the skipped read never asks on the wire'
    assert_equal 'role-vm', role[:name], 'the row still parses with the empty owner list'
    assert_equal [], role[:preferred_node_names]
  end
  # rubocop:enable Minitest/MultipleAssertions

  # -- the parser passes the three states through ------------------------------

  # rubocop:disable-next Minitest/MultipleAssertions
  def test_the_three_owner_states_survive_the_parser_apart
    restricted = subject.parse_role_read(
      envelope(rows: [row(preferredNodeNames: %w[node1 node3])])
    ).first
    unset = subject.parse_role_read(envelope(rows: [row(preferredNodeNames: [])])).first
    unknown = subject.parse_role_read(envelope(rows: [row(preferredNodeNames: nil)])).first
    absent = subject.parse_role_read(envelope(rows: [row])).first

    assert_equal %w[node1 node3], restricted[:preferred_node_names]
    # Exactly []: nil here would read the cluster's "no restricted list"
    # answer as "the field never arrived".
    assert_equal [], unset[:preferred_node_names]
    assert_nil unknown[:preferred_node_names]
    assert_nil absent[:preferred_node_names]
  end

  # -- the model carries it verbatim --------------------------------------------

  # No interpretation on this side: [] and nil are different claims about the
  # cluster and only the display layer is allowed to label them.
  def test_the_model_reports_preferred_node_names_verbatim
    restricted = Fog::Hyperv::Compute::ClusterVirtualMachineRole.new(preferred_node_names: %w[node1])
    unset = Fog::Hyperv::Compute::ClusterVirtualMachineRole.new(preferred_node_names: [])
    unknown = Fog::Hyperv::Compute::ClusterVirtualMachineRole.new(name: 'Virtual Machine x')

    assert_equal ['node1'], restricted.preferred_node_names
    assert_equal [], unset.preferred_node_names
    assert_nil unknown.preferred_node_names
  end

  # -- the fixture mirrors the real read's answer shapes -------------------------

  # mockvm1 carries the unset [] and mockvm2 a restricted one-node list, so
  # both real states have a mocked counterpart a plugin test can lean on.
  def test_a_mocked_role_reports_its_owner_list
    roles = @client.cluster_virtual_machine_roles.all
    first = roles.detect { |r| r.virtual_machine_id.to_s.casecmp(MOCKVM1).zero? }
    second = roles.detect { |r| r.virtual_machine_id.to_s.casecmp(MOCKVM2).zero? }

    assert_equal [], first.preferred_node_names
    assert_equal ['mock-node2'], second.preferred_node_names
  end
end
