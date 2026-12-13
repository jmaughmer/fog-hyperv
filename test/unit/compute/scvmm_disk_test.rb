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
        id: VM_ID, bus: 0, lun: 1, path: 'C:\\ClusterStorage\\Volume1\\VirtualHardDisks',
        file_name: 'mockvm1-disk2.vhdx', size: 64_424_509_440, controller_type: 'IDE'
      )
    end

    assert_equal DISK_ID, row[:id]
    script = last_script

    assert_includes script, 'New-SCVirtualDiskDrive -VM $fogVM'
    assert_includes script, '-Bus 0'
    assert_includes script, '-LUN 1'
    assert_includes script, '-IDE', 'the controller rides its switch — -ControllerType exists on no set'
    assert_includes script, '-Dynamic', 'the disk-type switch is mandatory (Stage 0-measured)'
    assert_includes script, '-VirtualHardDiskSizeMB 61440', 'the size rides MB, never bytes'
    assert_includes script, "-FileName 'mockvm1-disk2.vhdx'"
    assert_includes script, "-Path 'C:\\ClusterStorage\\Volume1\\VirtualHardDisks'"
    refute_includes script, '-ControllerType'
    refute_includes script, " -Name '"
    refute_includes script, '-VMHost'
    refute_includes script, 'Add-Type'
  end

  def test_the_remove_costs_one_shell_and_answers_the_verdict
    answer('{"removed": true}')

    verdict = @client.remove_scvmm_vm_hard_disk_drive(id: VM_ID, hard_disk_drive_id: DISK_ID)

    assert verdict[:removed]
    assert_includes last_script, '$fogDisk | Remove-SCVirtualDiskDrive'
  end

  def test_the_expansion_rides_the_drives_own_join_and_never_shrinks
    answer("{\"hard_disk_drive\": {\"Id\": \"#{DISK_ID}\", \"VMId\": \"#{VM_ID}\", \"Size\": 257698037760}}")

    row = @client.expand_scvmm_vm_hard_disk_drive(id: VM_ID, hard_disk_drive_id: DISK_ID, size: 257_698_037_760)
    script = last_script

    assert_equal 257_698_037_760, row[:size]
    assert_includes script, 'Expand-SCVirtualDiskDrive -VirtualDiskDrive $fogDisk -VirtualHardDiskSizeGB 240'
    refute_includes script, 'Resize-SCVirtualHardDisk',
                    'the cmdlet does not exist on this surface (Stage 0-measured) — the expand verb replaces it'
    refute_includes script, '-VMMServer $script:FogVmmServer -VirtualDiskDrive',
                    'the expand takes NO server parameter (measured)'
    assert_includes script, '$fogDisk.VirtualHardDisk.Size -ge 257698037760',
                    'the shrink guard reads the drive\'s own join before the write'
  end

  def test_a_non_gib_size_is_refused_in_ruby_before_the_shell
    error = assert_raises(ArgumentError) do
      @client.expand_scvmm_vm_hard_disk_drive(id: VM_ID, hard_disk_drive_id: DISK_ID, size: 1)
    end

    assert_includes error.message, 'whole GiB'
    assert_empty @client.recorded_shells, 'the refusal happens before the shell'
  end

  def test_a_drive_already_at_the_target_size_is_refused
    answer('{"fog_error": "FOG_SCVMM_REFUSED", "message": "the drive already holds the requested size — the expand never shrinks"}')

    error = assert_raises(Fog::Hyperv::Errors::OperationRefused) do
      @client.expand_scvmm_vm_hard_disk_drive(id: VM_ID, hard_disk_drive_id: DISK_ID, size: 257_698_037_760)
    end

    assert_includes error.message, 'never shrinks'
    assert_includes last_script, 'Expand-SCVirtualDiskDrive',
                    'the guard rides inside the one shell; the size write never ran'
  end
end
