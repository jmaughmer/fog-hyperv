# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The SCVMM disk-drive removal: the drive comes off the machine; the
    # underlying hard disk's fate (kept vs removed) is the caller's
    # decision, owned by the plugin's destroy flow.
    # @param id [String] the VMId or SCVMM ID of the machine
    # @param hard_disk_drive_id [String] the drive's SCVMM GUID
    # @return [Hash] the removal verdict
    def remove_scvmm_vm_hard_disk_drive(id:, hard_disk_drive_id:, scvmm_id: nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id, scvmm_id: scvmm_id)}
        #{scvmm.require_disk_snippet(id: hard_disk_drive_id)}
        $null = $fogDisk | Remove-SCVirtualDiskDrive
        $fogOut = [PSCustomObject]@{ removed = $true }
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body)
    end
  end

  class Mock
    def remove_scvmm_vm_hard_disk_drive(**args)
      requires args, :id, :hard_disk_drive_id

      handle_mock_response(_method: 'remove_scvmm_vm_hard_disk_drive')
    end
  end
end
