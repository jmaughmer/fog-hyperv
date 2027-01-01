# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/requests/edit_scvmm_vm_devices'
require 'fog/hyperv/compute/requests/set_scvmm_vm_network_adapter'
require_relative '../../support/recording_client'

# edit_scvmm_vm_devices: one shell for any number of adapter and disk changes,
# with every refusal that needs no server made before the shell opens.
class UnitScvmmDevicesTest < Minitest::Test
  VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  NIC_A = '3a4b5c6d-7e8f-4091-a2b3-c4d5e6f70819'
  NIC_B = '90c5d6e7-f809-41a2-b3c4-d5e6f7081921'
  DISK_ID = '5c6d7e8f-9a0b-41c2-d3e4-f5a6b7c8d9e0'
  GIB = 1_073_741_824

  def setup
    @client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test',
      hyperv_management_mode: :scvmm
    )
    answer('{"steps": [{"name": "set_adapter", "target": "adapter x", "result": "done", "message": null}], "completed": true}')
  end

  def answer(json)
    @client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(json, '', 0)
  end

  def script
    @client.recorded_shells.last[1]
  end

  def edit(**args)
    @client.edit_scvmm_vm_devices(id: VM_ID, **args)
  end

  def assert_refused(pattern, **args)
    error = assert_raises(ArgumentError) { edit(**args) }

    assert_match pattern, error.message
    assert_empty @client.recorded_shells, 'a refusal opens no shell'
  end

  def test_four_adapters_and_two_disks_cost_one_shell
    reply = edit(
      network_adapters: [{ action: 'set', network_adapter_id: NIC_A, mac_address: '00-16-D3-CC-00-1A' },
                         { action: 'add', vm_network: 'net-a' }, { action: 'add', vm_network: 'net-b' },
                         { action: 'remove', network_adapter_id: NIC_B }],
      hard_drives: [{ action: 'expand', hard_disk_drive_id: DISK_ID, size: 8 * GIB },
                    { action: 'add', bus: 0, lun: 2, file_name: 'data.vhdx', size: GIB }]
    )

    assert_equal 1, @client.recorded_shells.size
    assert reply[:completed]
    assert_equal 'set_adapter', reply[:steps].first[:name]
  end

  def test_every_lookup_comes_before_the_first_change
    edit(network_adapters: [{ action: 'set', network_adapter_id: NIC_A, vm_network: 'net-a' },
                            { action: 'add', vm_network: 'net-b', mac_address_pool: 'pool-1' }],
         hard_drives: [{ action: 'remove', hard_disk_drive_id: DISK_ID }])

    first_step = script.index("Fog-Step '")
    last_lookup = script.rindex("Fog-ScvmmSentinel 'FOG_SCVMM_NOT_FOUND'")

    assert_operator last_lookup, :<, first_step
  end

  def test_removals_run_first_then_changes_then_additions
    edit(network_adapters: [{ action: 'add', vm_network: 'net-a' }, { action: 'set', network_adapter_id: NIC_A, vlan_id: 7 },
                            { action: 'remove', network_adapter_id: NIC_B }])

    assert_equal %w[remove_adapter set_adapter add_adapter], script.scan(/^\s*Fog-Step '(\w+)'/).flatten
  end

  def test_a_shared_network_is_looked_up_once
    edit(network_adapters: [{ action: 'add', vm_network: 'net-a' }, { action: 'add', vm_network: 'net-a' }])

    assert_equal 1, script.scan('Get-SCVMNetwork').size
  end

  def test_a_mac_address_is_written_static_with_the_other_settings
    edit(network_adapters: [{ action: 'set', network_adapter_id: NIC_A, vlans_enabled: true, vlan_id: 7,
                              mac_address: '0016D3CC001A' }])

    assert_includes script,
                    "Set-SCVirtualNetworkAdapter -VLanEnabled $true -VLanID 7 -MACAddress '00:16:d3:cc:00:1a' -MACAddressType 'Static'"
  end

  def test_an_added_adapter_is_synthetic_and_takes_its_grants
    edit(network_adapters: [{ action: 'add', vm_network: 'net-a', mac_address_pool: 'pool-1',
                              ipv4_address_pool: 'pool-4', ip_address: '192.0.2.10' }])

    assert_includes script, '$fogState.Nic1 = New-SCVirtualNetworkAdapter -VM $fogVM -VMNetwork $fogNicNetwork -Synthetic'
    assert_includes script, 'Grant-SCMACAddress -MACAddressPool $fogPool1 -VirtualNetworkAdapter $fogState.Nic1'
    assert_includes script, '-StaticIPAddressPool $fogPool2 -GrantToObjectType VirtualNetworkAdapter ' \
                            "-GrantToObjectID $fogState.Nic1.Id -IPAddress '192.0.2.10'"
  end

  def test_the_answer_carries_the_written_mac_addresses
    answer('{"steps": [], "network_adapters": [{"action": "add", "id": "nic-9", "mac_address": "00:16:d3:cc:00:1a", ' \
           '"from_pool": true}], "completed": true}')

    reply = edit(network_adapters: [{ action: 'add', vm_network: 'net-a', mac_address_pool: 'pool-1' }])

    assert_equal ['add', 'nic-9', '00:16:d3:cc:00:1a', true],
                 reply[:network_adapters].first.values_at(:action, :id, :mac_address, :from_pool)
  end

  def test_an_expand_is_sent_in_whole_gib
    edit(hard_drives: [{ action: 'expand', hard_disk_drive_id: DISK_ID, size: 8 * GIB }])

    assert_includes script, 'Expand-SCVirtualDiskDrive -VirtualDiskDrive $fogDisk1 -VirtualHardDiskSizeGB 8'
  end

  def test_an_added_disk_accepts_and_emits_its_allocation_type
    edit(hard_drives: [{ action: 'add', bus: 0, lun: 2, file_name: 'data.vhdx', size: GIB,
                         disk_type: 'Fixed' }])

    assert_includes script, 'New-SCVirtualDiskDrive'
    assert_includes script, '-Fixed'
  end

  def test_a_failed_step_is_an_answer_and_not_an_error
    answer('{"steps": [{"name": "remove_disk", "target": "disk x", "result": "failed", "message": "in use"}], "completed": false}')

    reply = edit(hard_drives: [{ action: 'remove', hard_disk_drive_id: DISK_ID }])

    refute reply[:completed]
    assert_equal 'in use', reply[:steps].first[:message]
  end

  def test_a_bad_row_is_refused_before_any_shell
    assert_refused(/at least one change/)
    assert_refused(/action must be one of/, network_adapters: [{ action: 'move', network_adapter_id: NIC_A }])
    assert_refused(/requires network_adapter_id/, network_adapters: [{ action: 'set', vlan_id: 7 }])
    assert_refused(/does not take logical_switch/, network_adapters: [{ action: 'add', logical_switch: 'ls' }])
    assert_refused(/one row only/, network_adapters: [{ action: 'set', network_adapter_id: NIC_A, vlan_id: 7 },
                                                      { action: 'remove', network_adapter_id: NIC_A.upcase }])
    assert_refused(/not both/, network_adapters: [{ action: 'add', mac_address: '0016D3CC001A', mac_address_pool: 'pool-1' }])
    assert_refused(/whole number of GiB/, hard_drives: [{ action: 'expand', hard_disk_drive_id: DISK_ID, size: GIB + 1 }])
  end

  def test_failed_edit_dismisses_update_failed_state
    edit(hard_drives: [{ action: 'remove', hard_disk_drive_id: DISK_ID }])

    assert_includes script, 'Repair-SCVirtualMachine -VM $fogFresh -Dismiss -ErrorAction SilentlyContinue'
  end

  # --- single-NIC mode (scvmm_nic_execute) -----------------------------------

  def test_single_nic_refuses_out_of_range_vlan_ids
    [-1, 4095].each do |vlan|
      error = assert_raises(ArgumentError) do
        @client.set_scvmm_vm_network_adapter(id: VM_ID, network_adapter_id: NIC_A, vlan_id: vlan)
      end

      assert_match(/vlan_id/, error.message)
      assert_empty @client.recorded_shells, "vlan_id #{vlan} is refused before any shell"
    end
  end

  # --- pool reference case variants ------------------------------------------

  def test_case_variants_of_a_pool_ref_share_one_lookup
    edit(network_adapters: [{ action: 'add', vm_network: 'net-a', mac_address_pool: 'Pool-1' },
                            { action: 'add', vm_network: 'net-b', mac_address_pool: 'pool-1' }])

    assert_equal 1, script.scan('Get-SCMACAddressPool -VMMServer').size
    assert_equal 1, script.scan(/\$fogPool\d+ = Get-SCMACAddressPool/).size
  end

  def test_a_machine_without_any_id_is_refused
    assert_raises(ArgumentError) do
      @client.edit_scvmm_vm_devices(id: nil, hard_drives: [{ action: 'remove', hard_disk_drive_id: DISK_ID }])
    end
    assert_empty @client.recorded_shells
  end

  # Single-adapter mode runs one row, so its index is 1. A plain $fogNic set
  # inside the add step does not outlive that step: the pool grants that follow
  # must read the adapter back from the runner's hashtable.
  def test_a_single_adapter_add_reads_the_grants_from_the_runner_hashtable
    body = nil
    reply = { steps: [], network_adapter: nil, completed: true }
    Fog::Hyperv::Utils::ScvmmDevices.scvmm_nic_execute(
      action: 'add', id: VM_ID, vm_network: 'net-a',
      mac_address_pool: 'pool-1', ipv4_address_pool: 'pool-4', ip_address: '192.0.2.10'
    ) do |script_body|
      body = script_body
      reply
    end

    assert_includes body, '$fogState.Nic1 = New-SCVirtualNetworkAdapter',
                    'the add writes the adapter into the runner hashtable'
    assert_includes body, 'Grant-SCMACAddress -MACAddressPool $fogPool1 -VirtualNetworkAdapter $fogState.Nic1'
    assert_includes body, '-GrantToObjectID $fogState.Nic1.Id'
    refute_match(/VirtualNetworkAdapter \$fogNic\b/, body, 'the MAC grant must not use the out-of-scope $fogNic')
    refute_match(/GrantToObjectID \$fogNic\b/, body, 'the IP grant must not use the out-of-scope $fogNic')
  end
end
