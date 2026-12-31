# frozen_string_literal: true

require 'test_helper'
require_relative '../../support/recording_client'

# Pins SCVMM edge cases: stamped_adapter_rows blank guard, Mock stale scvmm_id fallback,
# checkpoint GUID validation, VLAN clearing, GiB disk expand units, and MAC pool taken-set sharing.
class UnitScvmmEdgeCasesTest < Minitest::Test
  VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  SCVMM_ID = 'b1c2d3e4-f5a6-4b7c-8d9e-0f1a2b3c4d5e'
  NIC_A = '3a4b5c6d-7e8f-4091-a2b3-c4d5e6f70819'
  NIC_B = '90c5d6e7-f809-41a2-b3c4-d5e6f7081921'
  DISK_ID = '5c6d7e8f-9a0b-41c2-d3e4-f5a6b7c8d9e0'
  GIB = 1_073_741_824

  def setup
    @client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'https://vmm.example.com:5986/wsman',
      hyperv_username: 'svc_vmm',
      hyperv_password: 'secret',
      hyperv_management_mode: :scvmm
    )
  end

  def answer(json)
    @client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(json, '', 0)
  end

  def last_script
    @client.recorded_shells.last[1]
  end

  def test_stamped_adapter_rows_leaves_vm_id_untouched_when_both_machine_ids_are_blank
    server = Fog::Hyperv::Compute::Server.new(service: @client)
    rows = server.send(:stamped_adapter_rows, [{ id: NIC_A, vm_id: nil }])

    assert_nil rows.first[:vm_id]
  end

  def test_mock_get_scvmm_vm_falls_back_to_id_when_scvmm_id_hint_is_stale
    Fog.mock!
    mock = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test', hyperv_management_mode: :scvmm)
    # The first row of the mock data has no machine ID yet.
    sample = mock.get_scvmm_vm.find { |row| row[:id] }

    refute_nil sample

    found = mock.get_scvmm_vm(id: sample[:id], scvmm_id: 'ffffffff-ffff-4fff-8fff-ffffffffffff')

    assert_equal sample[:id], found[:id]
  ensure
    Fog.unmock!
  end

  def test_remove_scvmm_vm_checkpoint_refuses_non_guid_checkpoint_id_pre_wire
    assert_raises(ArgumentError) do
      @client.remove_scvmm_vm_checkpoint(id: VM_ID, checkpoint_id: 'not-a-guid')
    end
    assert_empty @client.recorded_shells
  end

  def test_edit_scvmm_vm_devices_clears_vlan_with_explicit_false_value
    answer('{"steps": [{"name": "set_adapter", "target": "adapter x", "result": "done", "message": null}], ' \
           '"network_adapters": [], "completed": true}')
    @client.edit_scvmm_vm_devices(
      id: VM_ID,
      network_adapters: [{ action: 'set', network_adapter_id: NIC_A, vlans_enabled: false }]
    )

    assert_includes last_script, '-VLanEnabled $false'
  end

  def test_edit_scvmm_vm_devices_converts_expand_bytes_to_whole_gib
    answer('{"steps": [{"name": "expand_disk", "target": "disk x", "result": "done", "message": null}], ' \
           '"network_adapters": [], "completed": true}')
    @client.edit_scvmm_vm_devices(
      id: VM_ID,
      hard_drives: [{ action: 'expand', hard_disk_drive_id: DISK_ID, size: 12 * GIB }]
    )

    assert_includes last_script, '-VirtualHardDiskSizeGB 12'
  end

  def test_edit_scvmm_vm_devices_partial_failure_ledger_shape_passes_through
    reply_json = '{"steps":[' \
                 '{"name":"set_adapter","target":"adapter a","result":"failed","message":"locked"},' \
                 '{"name":"set_adapter","target":"adapter b","result":"skipped","message":null}],' \
                 '"network_adapters":[],"completed":false}'
    answer(reply_json)

    reply = @client.edit_scvmm_vm_devices(
      id: VM_ID,
      network_adapters: [
        { action: 'set', network_adapter_id: NIC_A, mac_address: '00:15:5d:01:02:03' },
        { action: 'set', network_adapter_id: NIC_B, mac_address: '00:15:5d:01:02:04' }
      ]
    )

    refute reply[:completed]
    assert_equal %w[failed skipped], reply[:steps].map { |step| step[:result] }
  end

  def test_scvmm_mac_taken_seed_lines_is_shared_between_create_and_finish
    create_block = Fog::Hyperv::Utils::ScvmmMac.scvmm_mac_init_block(
      avoid_macs: ['00:15:5d:aa:bb:cc'],
      network_adapters: [{ mac_address_pool: 'pool-1' }]
    )
    finish_block = Fog::Hyperv::Utils::ScvmmFinish.scvmm_finish_taken_seed(
      avoid_macs: ['00:15:5d:aa:bb:cc'],
      network_adapters: [],
      default_mac_pool: 'pool-1',
      host_group: nil
    )

    [create_block, finish_block].each do |script|
      assert_includes script, "$fogTaken['00155daabbcc'] = $true"
      assert_includes script, 'Get-SCVirtualNetworkAdapter -VMMServer $script:FogVmmServer -All'
    end
  end
end
