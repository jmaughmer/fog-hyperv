# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/requests/add_scvmm_vm_hard_disk_drive'
require 'fog/hyperv/compute/requests/remove_scvmm_vm_hard_disk_drive'
require 'fog/hyperv/compute/requests/expand_scvmm_vm_hard_disk_drive'
require_relative '../../support/recording_client'
require_relative '../../support/winrm_budget_helper'

# The SCVMM disk requests' contract: the add carries the caller's bus/lun/
# path/size and never invents a storage location, the removal answers the
# verdict, and the expansion resolves the drive's own underlying disk before
# the size write — a drive whose disk cannot be resolved is refused, never
# guessed at.
class UnitScvmmDiskTest < Minitest::Test
  include WinRmBudgetHelper

  VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  DISK_ID = 'a1d6e7f8-091a-42b3-c4d5-e6f708192a32'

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

  def last_script
    @client.recorded_shells.last[1]
  end

  def test_the_add_costs_one_shell_and_carries_the_callers_placement
    answer("{\"hard_disk_drive\": {\"Id\": \"#{DISK_ID}\", \"VMId\": \"#{VM_ID}\", \"Bus\": 0, \"Lun\": 1, \"Size\": 64424509440}}")

    row = assert_max_winrm_calls(@client, **WinRmBudgetHelper::BUDGETS[:scvmm_disk_requests]) do
      @client.add_scvmm_vm_hard_disk_drive(
        id: VM_ID, bus: 0, lun: 1, path: 'C:\\ClusterStorage\\Volume1\\VirtualHardDisks\\mockvm1-disk2.vhdx',
        size: 64_424_509_440, controller_type: 'IDE', name: 'mockvm1-disk2'
      )
    end

    assert_equal DISK_ID, row[:id]
    script = last_script

    assert_includes script, 'New-SCVirtualDiskDrive -VM $fogVM'
    assert_includes script, '-Bus 0'
    assert_includes script, '-Lun 1'
    assert_includes script, '-ControllerType \'IDE\''
    assert_includes script, '-Size 64424509440'
    assert_includes script, '-Name \'mockvm1-disk2\''
    refute_includes script, 'Add-Type'
  end

  def test_the_remove_costs_one_shell_and_answers_the_verdict
    answer('{"removed": true}')

    verdict = @client.remove_scvmm_vm_hard_disk_drive(id: VM_ID, hard_disk_drive_id: DISK_ID)

    assert verdict[:removed]
    assert_includes last_script, '$fogDisk | Remove-SCVirtualDiskDrive'
  end

  def test_the_expansion_resolves_the_underlying_disk_before_the_size_write
    answer("{\"hard_disk_drive\": {\"Id\": \"#{DISK_ID}\", \"VMId\": \"#{VM_ID}\", \"Size\": 257698037760}}")

    row = @client.expand_scvmm_vm_hard_disk_drive(id: VM_ID, hard_disk_drive_id: DISK_ID, size: 257_698_037_760)
    script = last_script

    assert_equal 257_698_037_760, row[:size]
    assert_includes script, 'Get-SCVirtualHardDisk -VMMServer $script:FogVmmServer'
    assert_includes script, '$_.Path -eq $fogDisk.Path'
    assert_includes script, 'Resize-SCVirtualHardDisk -VirtualHardDisk $fogVhd -Size 257698037760'
  end

  def test_a_drive_whose_disk_cannot_be_resolved_is_refused
    answer('{"fog_error": "FOG_SCVMM_REFUSED", "message": "the disk drive answers no resizable hard disk"}')

    error = assert_raises(Fog::Hyperv::Errors::OperationRefused) do
      @client.expand_scvmm_vm_hard_disk_drive(id: VM_ID, hard_disk_drive_id: DISK_ID, size: 1)
    end

    assert_includes error.message, 'no resizable hard disk'
    assert_includes last_script, 'Get-SCVirtualHardDisk',
                    'the resolve rides inside the one shell; the size write never ran'
  end
end
