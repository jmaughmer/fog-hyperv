# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/requests/get_scvmm_fabric'
require_relative '../../support/recording_client'
require_relative '../../support/winrm_budget_helper'

# The batched fabric read's contract: ONE shell for all sixteen sections
# (no per-section fan-out), a sections filter that runs ONLY the named
# readers, clusters and csvs sharing ONE Get-SCVMHostCluster read, the
# omitted-section empty shape, and the mock answering the same filter from
# its fixture with no machine behind it. The warm-cache budget (0 shells) is
# the plugin's fabric cache — declared in BUDGETS and consumed on the plugin
# side, exactly like available_storage_domains_warm.
class UnitGetScvmmFabricTest < Minitest::Test
  include WinRmBudgetHelper

  def setup
    @client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test',
      hyperv_management_mode: :scvmm
    )
  end

  def answer(json)
    @client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(json, '', 0)
  end

  def script_of(call)
    call[1]
  end

  # --- the cold budget: one shell, all sixteen sections in ONE script -------

  def test_the_cold_fabric_read_costs_exactly_one_shell
    answer('{"clusters": []}')

    assert_max_winrm_calls(@client, **WinRmBudgetHelper::BUDGETS[:scvmm_fabric_cold]) do
      @client.get_scvmm_fabric
    end

    assert_equal 1, @client.recorded_shells.size, 'all sections ride ONE script'
    script = script_of(@client.recorded_shells.first)

    %w[Get-SCVMHostCluster Get-SCVMHost Get-SCVMHostGroup Get-SCCloud
       Get-SCStorageClassification Get-SCVMNetwork Get-SCVMSubnet Get-SCLogicalSwitch
       Get-SCPortClassification Get-SCMACAddressPool Get-SCStaticIPAddressPool
       Get-SCVMTemplate Get-SCHardwareProfile Get-SCGuestOSProfile].each do |cmdlet|
      assert_includes script, cmdlet
    end
    assert_includes script, '$fogSections = [ordered]@{}'
  end

  def test_the_computed_identity_fields_carry_their_string_casts
    answer('{"hosts": [], "clouds": []}')

    @client.get_scvmm_fabric(sections: %i[hosts clouds])
    script = script_of(@client.recorded_shells.first)

    # Measured: an uncast [Guid] inside a Select-Object computed property
    # objectifies to a {"value","Guid"} object — no string consumer matches it.
    assert_includes script, '[string]$_.Data.HostClusterID'
    assert_includes script, '[string]$_.Data.HostGroupID'
    assert_includes script, 'ForEach-Object { [string]$_.Id }'
  end

  def test_the_enum_and_canonical_fields_ride_their_cast_computeds
    answer('{}')

    @client.get_scvmm_fabric(sections: %i[clusters vm_networks ip_pools])
    script = script_of(@client.recorded_shells.first)

    # The enum-shaped fields ride [string]-cast computeds, and ip_pools
    # projects the canonical is_ipv6 key: uncamelize mangles an IsIPv6 run
    # into :is_i_pv6.
    assert_includes script, "@{n='VirtualizationPlatform';e={[string]$_.VirtualizationPlatform}}"
    assert_includes script, "@{n='IsolationType';e={[string]$_.IsolationType}}"
    assert_includes script, "@{n='is_ipv6';e={$_.IsIPv6}}"
    refute_includes script, 'CaIpAddressPoolType', 'the unused pool-type fields are dropped'
    refute_includes script, 'PaIpAddressPoolType'
  end

  def test_the_mac_pool_join_projects_the_live_host_groups
    answer('{}')

    @client.get_scvmm_fabric(sections: %i[mac_pools])
    script = script_of(@client.recorded_shells.first)

    # The pool's HostGroups is the live-verified property; the raw
    # HostGroupIds name the object does not carry would degrade to a phantom.
    assert_includes script,
                    "@{n='HostGroupIds';e={@($_.HostGroups | Where-Object { $null -ne $_ } | " \
                    'ForEach-Object { [string]$_.Id })}}'
  end

  def test_the_logical_switch_section_carries_no_phantom_association_fields
    answer('{}')

    @client.get_scvmm_fabric(sections: %i[logical_switches])
    script = script_of(@client.recorded_shells.first)

    # SCVMM 2025 exposes neither HostIds nor PortClassificationIds on a logical
    # switch, nor any linking cmdlet: the phantom fields are dropped, not
    # projected as nulls (the plugin's gate fails OPEN on the unknown).
    refute_includes script, 'HostIds'
    refute_includes script, 'PortClassificationIds'
  end

  def test_the_confirmed_phantom_fields_are_dropped_from_their_sections
    answer('{}')

    @client.get_scvmm_fabric
    script = script_of(@client.recorded_shells.first)

    # The review's confirmed always-null fields: a projection that asks for
    # them answers nulls the plugin's cache would serve as real — dropped,
    # never null-projected.
    %w[VmNetworkIds StorageClassificationIds MemoryCapacity CpuCapacity
       VirtualMachinePath ParentId MemoryMB CloudCapable HardwareProfileId].each do |phantom|
      refute_includes script, phantom
    end
  end

  def test_the_template_section_projects_the_operating_system_as_a_name_string
    answer('{}')

    @client.get_scvmm_fabric(sections: %i[vm_templates])
    script = script_of(@client.recorded_shells.first)

    assert_includes script, "@{n='OperatingSystem';e={$_.OperatingSystem.Name}}",
                    'the template row carries the OS name, never the object the JSON cannot name'
  end

  def test_the_guest_os_profiles_section_reads_and_projects_the_os_name
    answer('{}')

    fabric = @client.get_scvmm_fabric(sections: %i[guest_os_profiles])
    script = script_of(@client.recorded_shells.first)

    assert_equal %i[guest_os_profiles], fabric.keys
    assert_includes script, 'Get-SCGuestOSProfile'
    assert_includes script,
                    "@{n='OperatingSystem';e={if ($_.OperatingSystem) { $_.OperatingSystem.Name } else { $null }}}"
  end

  def test_the_template_section_projects_nic_and_disk_counts
    answer('{}')

    @client.get_scvmm_fabric(sections: %i[vm_templates])
    script = script_of(@client.recorded_shells.first)

    assert_includes script, "@{n='NicCount';e={@($_.VirtualNetworkAdapters).Count}}"
    assert_includes script, "@{n='DiskCount';e={@($_.VirtualDiskDrives).Count}}"
  end

  def test_the_fabric_answers_the_contract_array_fields_as_arrays
    answer('{"clouds": [{"Name": "c1", "HostGroupIds": "hg-1"}], ' \
           '"mac_pools": [{"Name": "p1"}], ' \
           '"vm_subnets": [{"Name": "s1", "SubnetVlans": [10]}]}')

    fabric = @client.get_scvmm_fabric(sections: %i[clouds mac_pools vm_subnets])

    assert_equal ['hg-1'], fabric[:clouds].first[:host_group_ids], 'a scalar rides the one wrap'
    assert_equal [], fabric[:mac_pools].first[:host_group_ids],
                 'a pool the wire did not answer still promises the array'
    assert_equal [10], fabric[:vm_subnets].first[:subnet_vlans]
  end

  def test_a_second_read_costs_one_more_shell_and_no_probes_fan_out
    answer('{"clusters": []}')

    @client.get_scvmm_fabric
    @client.get_scvmm_fabric

    assert_equal 2, @client.recorded_shells.size,
                 'each read is one shell: the reused registry adds no per-call probes'
  end

  # --- the sections filter: only the named readers run -----------------------

  def test_the_filter_runs_only_the_named_readers
    answer('{"clusters": []}')

    fabric = @client.get_scvmm_fabric(sections: %i[clusters])
    script = script_of(@client.recorded_shells.first)

    assert_equal %i[clusters], fabric.keys, 'the answer carries ONLY the named section'
    assert_includes script, "$fogSections['clusters']"
    refute_includes script, "$fogSections['hosts']"
    refute_includes script, 'Get-SCVMTemplate'
  end

  def test_the_clusters_and_csvs_sections_share_one_cluster_read
    answer('{"csvs": []}')

    fabric = @client.get_scvmm_fabric(sections: %i[csvs])
    script = script_of(@client.recorded_shells.first)

    assert_equal %i[csvs], fabric.keys
    assert_includes script, '$fogClusters = @(Get-SCVMHostCluster',
                    'csvs alone still pays the ONE cluster read it is composed from'
    assert_includes script, '$fogSections[\'csvs\']'
    refute_includes script, "$fogSections['clusters']"
  end

  def test_an_unknown_section_is_refused_naming_it
    error = assert_raises(ArgumentError) { @client.get_scvmm_fabric(sections: %i[bogus]) }
    assert_includes error.message, ':bogus'
  end

  # --- the answer side: slicing and the omitted-section empty shape ----------

  def test_the_answer_is_decoded_uncamelized_and_sliced
    answer('{"clusters": [{"Name": "hv-cluster.example.com"}], "hosts": []}')

    fabric = @client.get_scvmm_fabric(sections: %i[clusters hosts])

    assert_equal 'hv-cluster.example.com', fabric[:clusters].first[:name]
    assert_equal [], fabric[:hosts]
  end

  def test_an_omitted_section_decodes_to_its_empty_shape_never_a_crash
    answer('{"clusters": []}')

    fabric = @client.get_scvmm_fabric

    assert_equal Fog::Hyperv::Utils::Scvmm::SECTIONS, fabric.keys
    assert_equal [], fabric[:hosts], 'a section the answer omits decodes empty'
    assert_equal({}, fabric[:server])
  end

  # --- the mock: the fixture answers the same filter, no machine --------------

  def test_the_mock_answers_the_whole_fabric_from_its_fixture
    Fog.mock!
    mock = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test',
                            hyperv_management_mode: :scvmm)

    fabric = mock.get_scvmm_fabric

    assert_equal Fog::Hyperv::Utils::Scvmm::SECTIONS, fabric.keys
    assert_equal 'cluster-1.example.com', fabric[:clusters].first[:name]
    # The captured csvs carry the full mount path, not the bare volume name the
    # fabricated fixture used to invent.
    assert_equal 'C:\ClusterStorage\Volume3', fabric[:csvs].first[:name]
    assert_equal 'scvmm.example.com', fabric[:server][:name]
  ensure
    Fog.unmock!
  end

  def test_the_mock_honours_the_sections_filter
    Fog.mock!
    mock = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test',
                            hyperv_management_mode: :scvmm)

    fabric = mock.get_scvmm_fabric(sections: %i[clusters vm_networks])

    assert_equal %i[clusters vm_networks], fabric.keys
    assert_equal 'vm-network-1', fabric[:vm_networks].first[:name]
  ensure
    Fog.unmock!
  end
end
