# frozen_string_literal: true

require 'test_helper'

require 'fog/json'

# The rules the clustered-role requests share. These are the guards that stand
# between "the cluster did not answer my question" and "the cluster said the
# machine has no role" — the second of which licenses destroying that machine's
# disks — so every refusal branch is tested, not just the happy path.
class UnitClusterRoleTest < Minitest::Test
  CLUSTER_GROUP_COMMAND = 'Microsoft.FailoverClusters.PowerShell.GetClusterGroupCommand'
  GUID = 'e8f37f42-5b1a-4c2d-9e6f-0a1b2c3d4e5f'
  OTHER_GUID = '416e49fd-28dd-413c-9743-aa3e69e4807d'

  def subject
    Fog::Hyperv::Utils::ClusterRole
  end

  def envelope(rows: [], miss: '', cluster_name: 'mock-cluster')
    Fog::JSON.encode(clusterName: cluster_name, miss: miss, roles: rows)
  end

  def row(name: 'role-vm', group_type: 'VirtualMachine', vm_id: GUID, owner_node: 'node2', **extra)
    # virtualMachineId is the key the read script actually emits; a fixture
    # written with vmId once hid a validator that refused every live read.
    { name: name, groupType: group_type, virtualMachineId: vm_id, ownerNode: owner_node, state: 2, priority: 0 }.merge(extra)
  end

  # -- identifier validation --------------------------------------------------

  def test_a_canonical_guid_is_accepted_and_returned
    assert_equal GUID, subject.validate_role_identifier!(GUID, 'req')
    assert_equal GUID.upcase, subject.validate_role_identifier!(GUID.upcase, 'req')
    assert_equal GUID, subject.validate_role_identifier!("  #{GUID}  ", 'req')
  end

  # The dangerous ones: each of these would leave the remote enumeration
  # unfiltered (an unbound -VMId answers with every group), so the
  # refusal has to happen client-side.
  def test_identifiers_that_would_unfilter_the_remote_query_are_refused
    [nil, '', '   ', 'not-a-guid', 'e8f37f42-5b1a-4c2d-9e6f', "#{GUID}extra",
     '00000000-0000-0000-0000-000000000000', '00000000-0000-0000-0000-000000000000'.upcase,
     "e8f37f42-5b1a-4c2d-9e6f-0a1b2c3d4e5'"].each do |bad|
      assert_raises(Fog::Hyperv::Errors::InvalidRoleIdentifier, "expected #{bad.inspect} to be refused") do
        subject.validate_role_identifier!(bad, 'req')
      end
    end
  end

  def test_group_names_are_refused_when_empty_or_quote_bearing
    [nil, '', '  ', "it's", 'say `hi', 'cost $5', 'web*', 'web[12]', "line\nbreak"].each do |bad|
      assert_raises(Fog::Hyperv::Errors::InvalidRoleIdentifier, "expected #{bad.inspect} to be refused") do
        subject.validate_role_name!(bad, 'req')
      end
    end

    ['ROLETEST', 'Virtual Machine web 01', 'backup.domain.local'].each do |good|
      assert_equal good, subject.validate_role_name!(good, 'req')
    end
  end

  # -- the error classifier ---------------------------------------------------

  # Both prefixes are the recognised "nothing matched" states.
  def test_the_recognised_not_found_prefixes_classify_as_absent
    ["PSArgument,#{CLUSTER_GROUP_COMMAND}",
     "ClusterObjectNotFound,#{CLUSTER_GROUP_COMMAND}",
     "psargument,#{CLUSTER_GROUP_COMMAND.downcase}",
     '  PSArgument,Microsoft.FailoverClusters.PowerShell.GetClusterGroupCommand  '].each do |fqe|
      assert subject.not_found_fqe?(fqe), "expected #{fqe.inspect} to classify as absent"
    end
  end

  # And only those: the VM-exists-no-role arm's discriminator was never
  # captured, so nothing outside this table may read as absent — a down
  # cluster, another cmdlet's failure, or a message that merely quotes the
  # token all stay unknown.
  def test_everything_outside_the_recognised_table_stays_unknown
    [nil, '',
     "ClusterObjectNotFound,#{CLUSTER_GROUP_COMMAND}".sub('Cluster', 'Clustr'),
     "SomeOther,#{CLUSTER_GROUP_COMMAND}",
     'PSArgument,Microsoft.FailoverClusters.PowerShell.GetClusterNodeCommand',
     'a message saying PSArgument,GetClusterGroupCommand in passing'].each do |fqe|
      refute subject.not_found_fqe?(fqe), "expected #{fqe.inspect} to stay unknown"
    end
  end

  def test_the_fqe_is_read_from_the_error_record_line_only
    err = "Get-ClusterGroup : Cannot find\r\n" \
          "+ CategoryInfo : InvalidArgument: (:) [Get-ClusterGroup], ClusterCmdletException\r\n" \
          "+ FullyQualifiedErrorId : PSArgument,#{CLUSTER_GROUP_COMMAND}\r\n"

    assert_equal "PSArgument,#{CLUSTER_GROUP_COMMAND}", subject.extract_fqe(err)

    [nil, '', 'nothing that looks like a record', 'mentioning FullyQualifiedErrorId : but not as a record'].each do |text|
      assert_nil subject.extract_fqe(text), "expected #{text.inspect} to yield no record line"
    end
  end

  # -- the read script --------------------------------------------------------

  # The witness leg is what makes "no role" safe to read: the script asks
  # Get-Cluster who is answering before it asks Get-ClusterGroup what is
  # there, and both answers print as one JSON object. A node that cannot name
  # its cluster cannot get as far as saying a machine has no role.
  def test_the_read_script_asks_who_is_answering_before_asking_what_is_there
    script = subject.build_read_script(vm_id: GUID, name: nil)

    assert_includes script, '$cluster = Get-Cluster'
    assert_includes script, "Get-ClusterGroup -VMId ([guid]'#{GUID}')"
    assert_includes script, 'ConvertTo-Json'
  end

  def test_the_read_script_catches_the_role_legs_own_miss
    script = subject.build_read_script(vm_id: nil, name: nil)

    assert_includes script, "$answer['miss'] = $_.FullyQualifiedErrorId"
    assert_includes script, '@(Get-ClusterGroup)'
  end

  # One unhealthy VM resource's parameter read used to abort the ENTIRE
  # unfiltered listing (the map ran outside any try/catch). Each resource's
  # read now rides inside a try: the resource that cannot answer simply has
  # no VM id in the map.
  def test_the_unfiltered_reads_parameter_map_wraps_each_resource_read
    script = subject.build_read_script(vm_id: nil, name: nil)
    foreach_at = script.index('foreach ($fogRes in')

    assert foreach_at, 'the unfiltered read still maps VM ids per resource'

    try_at = script.index('try {', foreach_at)
    param_at = script.index('Get-ClusterParameter', foreach_at)
    catch_at = script.index('} catch {', foreach_at)

    assert_operator try_at, :<, param_at, 'the parameter read rides inside the try'
    assert_operator param_at, :<, catch_at, 'and the catch answers the resource that could not'
  end

  # The transport settings the shell already applies are not restated here,
  # and the one preference the role read does set is scoped inside the
  # script-block call (& { ... }) so it never leaks into the reused runspace's
  # global scope — a leaked preference would change what a later request
  # on the same runspace hears on its warning stream.
  def test_the_read_script_silences_warnings_scoped_and_repeats_no_shell_settings
    script = subject.build_read_script(vm_id: GUID)

    refute_includes script, "$ErrorActionPreference = 'Stop'"
    assert_includes script, '& {', 'the body rides inside a script-block call'
    warning_line = script.lines.find { |line| line.include?("$WarningPreference = 'SilentlyContinue'") }

    assert warning_line, 'the script must silence the CredSSP warning notice'
    block = script[script.index('& {')..script.rindex('}').to_i]

    assert_includes block, warning_line.strip, 'the preference is scoped inside the block, not the global scope'
  end

  def test_the_read_script_asks_the_name_filter_when_no_guid_was_given
    script = subject.build_read_script(vm_id: nil, name: 'Virtual Machine web01')

    assert_includes script, "-Name 'Virtual Machine web01'"
    refute_includes script, '-VMId'
  end

  # The builder embeds its filter as a script literal, so it runs the
  # validators itself: an identifier that would switch the remote filter off
  # must be refused here even if a caller skipped its own check.
  def test_the_read_script_refuses_values_that_would_unfilter_it
    assert_raises(Fog::Hyperv::Errors::InvalidRoleIdentifier) do
      subject.build_read_script(vm_id: subject::EMPTY_GUID, name: nil)
    end

    assert_raises(Fog::Hyperv::Errors::InvalidRoleIdentifier) do
      subject.build_read_script(vm_id: nil, name: 'web*')
    end
  end

  # -- the removal script -----------------------------------------------------

  def test_the_removal_script_identifies_the_group_before_removing_anything
    script = subject.build_removal_script(GUID)

    assert_includes script, "$vmid = '#{GUID}'"
    assert_includes script, '$groups.Count -ne 1'
    assert_includes script, %($group.GroupType -ne 'VirtualMachine')
  end

  def test_the_removal_script_proves_the_removal_and_otherwise_stays_silent
    script = subject.build_removal_script(GUID)

    # -InputObject rides the resolved group: -Name would bind the name as a
    # wildcard, and a bracketed machine name (web[01]) matches nothing — or
    # the wrong group — through it. The proof re-read rides the machine id.
    assert_includes script, 'Remove-ClusterGroup -InputObject $group -Force -RemoveResources'
    assert_includes script, 'Get-ClusterGroup -VMId ([guid]$vmid)'
    refute_includes script, 'Get-ClusterGroup -Name'
    refute_includes script, 'Remove-ClusterGroup -Name'
    # The read-back accepts both recognised miss spellings and nothing else:
    # the filter's existence is proven by the lookup above answering through
    # it, so a PSArgument there is the miss, never an unsupported parameter.
    assert_includes script, "$proven = $fullyQualifiedErrorId -like 'PSArgument*' -or"
    assert_includes script, "$fullyQualifiedErrorId -like 'ClusterObjectNotFound*'"
    assert_includes script, 'if (-not $proven) { throw }'
    refute_includes script, 'ConvertTo-Json'
  end

  # The refusal text has to render the count by PowerShell concatenation: #{}
  # inside this heredoc is Ruby interpolation, evaluated while building the
  # script — the defect the original had (#{$groups.Count} raised here, at
  # script-build time, invisible to every mocked test).
  def test_the_removal_script_never_interpolates_remote_values_in_ruby
    script = subject.build_removal_script(GUID)

    assert_includes script, "'the role read answered ' + $groups.Count +"
    refute_includes script, '#{'
  end

  def test_the_removal_script_refuses_an_identifier_that_would_unfilter_it
    assert_raises(Fog::Hyperv::Errors::InvalidRoleIdentifier) { subject.build_removal_script(subject::EMPTY_GUID) }
    assert_raises(Fog::Hyperv::Errors::InvalidRoleIdentifier) { subject.build_removal_script(nil) }
  end

  # -- the machine id's real home  ------
  #
  # A real cluster group matched by -VMId carries VmID = NULL: the property
  # the original scripts read is not populated on the build the capture ran
  # on (Server 2025 / FailoverCluster 26100), so a read attributed nothing
  # (RoleReadUninterpretable on its own match) and a removal refused itself
  # before removing (the '' -ne id arm fired). The id's real home is the VM
  # resource's VMId cluster parameter — the same value the -VMId filter
  # matches on — so both scripts resolve through it when the direct property
  # is null, and a group whose id cannot be resolved at all stays refused
  # rather than being read as agreement.

  def test_the_read_script_resolves_the_machine_id_from_the_vm_resource
    script = subject.build_read_script(vm_id: GUID, name: nil)

    assert_includes script, subject::VM_ID_HELPER, 'the read carries the shared resolution helper'
    assert_includes script, 'virtualMachineId = $vmIdText', 'the row carries the resolved id, not the null property'
    refute_includes script, "\n    vmId = $vmIdText",
                    'the same GUID rides once, under the name the model and the plugin read'
  end

  # W6: only virtual machine groups survive the filter line, and it runs
  # BEFORE the loop — the preferred-owners read is dialed once per VM role
  # and never for the cluster's own groups. A name that lands on the Core
  # Cluster Group answers no role, which is the honest miss.
  def test_the_read_script_keeps_virtual_machine_groups_before_the_loop
    unfiltered = subject.build_read_script(vm_id: nil, name: nil)
    filter = unfiltered.index("$groups | Where-Object { $_.GroupType -eq 'VirtualMachine' }")
    owners = unfiltered.index('Get-ClusterOwnerNode')

    assert filter, 'the unfiltered group list is trimmed to VM roles'
    assert_operator filter, :<, owners, 'the trim runs before any owner read'

    # A filtered read answers what its filter matched: a trim HERE would hide
    # a non-VM group from the row check that names it, so the trimmed read is
    # the unfiltered one alone.
    [subject.build_read_script(vm_id: GUID, name: nil),
     subject.build_read_script(vm_id: nil, name: 'web1')].each do |script|
      refute_includes script, "GroupType -eq 'VirtualMachine'",
                      'a filtered read keeps every group its filter matched'
    end
  end

  # The unfiltered read walks every role, so every row's machine id comes
  # from ONE cluster-wide enumeration of the VM resources — the old shape
  # asked Get-ClusterResource once per group over the same cluster.
  def test_the_unfiltered_read_fetches_the_machine_ids_in_bulk
    script = subject.build_read_script(vm_id: nil, name: nil)

    assert_includes script, '$fogVmId = @{}'
    assert_includes script, "Get-ClusterResource | Where-Object { $_.ResourceType.Name -eq 'Virtual Machine' }"
    assert_includes script, '$fogVmId[[string]$fogRes.OwnerGroup.Name] = [string]$fogParam.Value'
    assert_includes script, '$fogVmId[[string]$group.Name]', 'the rows resolve through the bulk map'
    refute_includes script, 'function Get-FogHypervGroupVmId',
                    'the bulk map replaces the per-group helper for the full walk'
  end

  def test_the_filtered_read_resolves_one_id_without_enumerating_the_cluster
    script = subject.build_read_script(vm_id: GUID, name: nil)

    assert_includes script, '$vmIdText = Get-FogHypervGroupVmId $group'
    refute_includes script, '$fogVmId = @{}', 'one asked group does not enumerate the whole cluster for its id'
  end

  def test_the_removal_script_resolves_the_id_before_comparing_it
    script = subject.build_removal_script(GUID)

    assert_includes script, "$resolvedId -eq ''", 'a group whose id resolves to nothing is refused, not agreed with'
    assert_includes script, '$resolvedId -ine $vmid', 'the comparison runs on the resolved id, case-insensitively'
    refute_includes script, '([string]$group.VmID) -ne $vmid', 'the null property must not decide the comparison'
  end

  # The resolution is shared, so a fix cannot land on one script and drift
  # from the other.
  def test_both_scripts_share_one_resolution_helper
    read = subject.build_read_script(vm_id: GUID, name: nil)
    remove = subject.build_removal_script(GUID)
    helper = subject::VM_ID_HELPER

    assert_includes read, helper
    assert_includes remove, helper
    assert_includes helper, '(Get-ClusterParameter -InputObject $vmResource -Name VMId).Value',
                    'the helper resolves the id from the VM resource parameter when the property is null'
  end

  # -- the read parser --------------------------------------------------------

  # Silence is not absence: the script always prints its envelope, and every
  # recognised miss arrives as a named error, never as an empty success.
  def test_empty_and_unshaped_answers_are_refused_not_read
    [[nil, 'nil stdout'], ['', 'empty stdout'], ['   ', 'blank stdout'], ['not json', 'undecodable'],
     ['[1,2]', 'array instead of object'], ['"text"', 'string instead of object']].each do |value, _why|
      assert_raises(Fog::Hyperv::Errors::RoleReadUninterpretable, "expected #{value.inspect} to be refused") do
        subject.parse_role_read(value, vm_id: GUID)
      end
    end
  end

  # The witness leg exists so that "no role" is only ever read while a cluster
  # is answering: an envelope without a cluster identity came from nowhere.
  def test_an_answer_without_an_answering_cluster_is_refused
    assert_raises(Fog::Hyperv::Errors::RoleReadUninterpretable) do
      subject.parse_role_read(envelope(miss: "PSArgument,#{CLUSTER_GROUP_COMMAND}", cluster_name: ''), vm_id: GUID)
    end

    assert_raises(Fog::Hyperv::Errors::RoleReadUninterpretable) do
      subject.parse_role_read(envelope(cluster_name: 'mock-cluster2'), cluster_name: 'mock-cluster')
    end

    rows = subject.parse_role_read(envelope(rows: [row], cluster_name: 'Mock-Cluster'), cluster_name: 'mock-cluster', vm_id: GUID)

    # same cluster, different case, is the same cluster
    assert_equal 1, rows.size
  end

  def test_a_recognised_miss_is_the_only_empty_answer
    assert_equal [], subject.parse_role_read(envelope(miss: "PSArgument,#{CLUSTER_GROUP_COMMAND}"), vm_id: GUID)
    assert_equal [], subject.parse_role_read(envelope(miss: "ClusterObjectNotFound,#{CLUSTER_GROUP_COMMAND}"), name: 'gone')
  end

  # The VM-exists-no-role state has no captured discriminator; any other caught
  # error stays an error.
  def test_an_unrecognised_miss_state_raises
    assert_raises(Fog::Hyperv::Errors::RoleReadUninterpretable) do
      subject.parse_role_read(envelope(miss: "ClusterCmdletException,#{CLUSTER_GROUP_COMMAND}"), vm_id: GUID)
    end
  end

  def test_a_filtered_read_of_nothing_without_an_error_is_refused
    assert_raises(Fog::Hyperv::Errors::RoleReadUninterpretable) do
      subject.parse_role_read(envelope(rows: []), vm_id: GUID)
    end
  end

  def test_answers_that_cannot_be_tied_to_the_machine_are_refused
    # Two groups for one machine; a group belonging to a different machine; a
    # group that is not a machine role; a group that is not the name asked for.
    [[envelope(rows: [row, row(name: 'second')]), { vm_id: GUID }],
     [envelope(rows: [row(vm_id: OTHER_GUID)]), { vm_id: GUID }],
     [envelope(rows: [row(group_type: 'ClusterGroup')]), { name: 'role-vm' }],
     [envelope(rows: [row(name: 'other-vm')]), { name: 'role-vm' }]].each do |answer, filters|
      assert_raises(Fog::Hyperv::Errors::RoleReadUninterpretable) do
        subject.parse_role_read(answer, **filters)
      end
    end
  end

  def test_a_tied_answer_is_returned_with_the_machine_id_under_both_names
    rows = subject.parse_role_read(envelope(rows: [row]), vm_id: GUID)

    assert_equal 1, rows.size
    assert_equal [GUID, GUID], rows.first.values_at(:vm_id, :virtual_machine_id)
    assert_equal 'node2', rows.first[:owner_node]
  end

  # A row that already carries the machine id under the attribute name the model
  # reads keeps its own value: mirroring across is a fill-in, not an override.
  # The legacy single-name shape (vmId only) still resolves.
  def test_a_row_carrying_virtual_machine_id_keeps_its_own_value
    legacy = { name: 'role-vm', groupType: 'VirtualMachine', vmId: GUID, ownerNode: 'node2', state: 2, priority: 0 }

    assert_equal GUID, subject.parse_role_read(envelope(rows: [legacy]), name: 'role-vm').first[:virtual_machine_id]

    rows = subject.parse_role_read(envelope(rows: [row(virtualMachineId: OTHER_GUID)]), name: 'role-vm')

    assert_equal OTHER_GUID, rows.first[:virtual_machine_id]
  end

  # The live read script emits virtualMachineId while the
  # validator looked only at vm_id, so a perfectly matching cluster role was
  # refused as a different machine — the fixture had drifted from the script's
  # emitted key and hid it. Pin both sides of the contract.
  def test_a_script_shaped_row_is_tied_by_the_key_the_script_writes
    assert_includes subject.build_read_script(vm_id: GUID, name: nil), 'virtualMachineId = $vmIdText',
                    'if the script renames its answer key, the parser and fixtures move together'

    script_row = { name: 'role-vm', groupType: 'VirtualMachine', virtualMachineId: GUID,
                   ownerNode: 'node2', state: 2, priority: 0 }
    rows = subject.parse_role_read(envelope(rows: [script_row]), vm_id: GUID)

    assert_equal [GUID, GUID], rows.first.values_at(:vm_id, :virtual_machine_id)

    assert_raises(Fog::Hyperv::Errors::RoleReadUninterpretable, 'a script-shaped row for another machine stays refused') do
      subject.parse_role_read(envelope(rows: [script_row.merge(virtualMachineId: OTHER_GUID)]), vm_id: GUID)
    end
    assert_raises(Fog::Hyperv::Errors::RoleReadUninterpretable, 'a script-shaped row without a machine id is no proof') do
      subject.parse_role_read(envelope(rows: [script_row.merge(virtualMachineId: '')]), vm_id: GUID)
    end
  end

  def test_an_unfiltered_read_keeps_only_virtual_machine_groups
    rows = subject.parse_role_read(
      envelope(rows: [row, row(name: 'cluster-group', group_type: 'ClusterGroup', vm_id: ''),
                      row(name: 'other-vm', vm_id: OTHER_GUID)])
    )

    assert_equal %w[role-vm other-vm], rows.map { |r| r[:name] }
  end

  # -- the node identity guard ------------------------------------------------

  # A single hostname is matched alongside its NETBIOS truncation, because a node
  # whose DNS name exceeds 15 chars reports the truncated form through
  # $env:COMPUTERNAME.
  def test_the_node_guard_accepts_a_single_name_with_its_netbios_truncation
    guard = subject.build_node_identity_guard('node1')

    assert_includes guard, "'node1'"
    assert_includes guard, '$env:COMPUTERNAME -notin @('
    assert_includes guard, 'fog_hyperv node identity mismatch'
  end

  # A name longer than the NETBIOS limit must contribute its 15-char prefix too.
  def test_the_node_guard_expands_long_names_to_their_netbios_truncation
    guard = subject.build_node_identity_guard('this-is-a-very-long-cluster-node-name')

    assert_includes guard, "'this-is-a-very-'"
    assert_includes guard, "'this-is-a-very-long-cluster-node-name'"
  end

  def test_the_node_guard_accepts_an_array_of_candidates_deduplicated
    guard = subject.build_node_identity_guard(%w[node1 node2 NODE1])

    assert_includes guard, "'node1'"
    assert_includes guard, "'node2'"
    assert_equal 1, guard.scan("'node1'").size, 'a repeated candidate is listed once'
  end

  # An FQDN matches under its short label too: a node's $env:COMPUTERNAME is
  # the label, never the dotted form — and never the dotted form truncated to
  # 15 chars, which is what the old candidate list produced.
  def test_the_node_guard_expands_an_fqdn_to_its_short_label
    guard = subject.build_node_identity_guard('hv01.example.com')

    assert_includes guard, "'hv01'"
    assert_includes guard, "'hv01.example.com'"
    refute_includes guard, "'hv01.example.co'",
                    'the truncated dotted form names no node'
  end

  def test_the_node_guard_expands_a_long_fqdn_to_the_truncated_short_label
    guard = subject.build_node_identity_guard('longhostname1234.example.com')

    assert_includes guard, "'longhostname123'"
    assert_includes guard, "'longhostname1234'"
  end

  # $env:COMPUTERNAME is never an IP: an address candidate is the wrong kind
  # of name, refused rather than truncated into a bogus candidate.
  def test_the_node_guard_refuses_an_ip_literal
    ['198.51.100.10', ['node1', '192.0.2.5']].each do |bad|
      assert_raises(ArgumentError, "expected #{bad.inspect} to be refused") do
        subject.build_node_identity_guard(bad)
      end
    end
  end

  def test_the_node_guard_refuses_invalid_or_empty_names
    ['bad;name', '', ' ', ['ok', 'bad name'], []].each do |bad|
      assert_raises(ArgumentError, "expected #{bad.inspect} to be refused") do
        subject.build_node_identity_guard(bad)
      end
    end
  end
end
