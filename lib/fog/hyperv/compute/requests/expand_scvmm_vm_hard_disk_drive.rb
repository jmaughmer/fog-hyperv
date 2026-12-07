# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The SCVMM disk expansion: the drive resolves inside the machine, its
    # underlying hard disk resolves by the drive's own path, and
    # Resize-SCVirtualHardDisk carries the new size — the answer is the
    # re-read drive row. A drive whose disk cannot be resolved is refused:
    # the size write needs the disk object, never a guess.
    # @param id [String] the VMId or SCVMM ID of the machine
    # @param hard_disk_drive_id [String] the drive's SCVMM GUID
    # @param size [Integer] the new size in bytes
    # @return [Hash] the drive row after the expansion
    def expand_scvmm_vm_hard_disk_drive(id:, hard_disk_drive_id:, size:)
      scvmm = Fog::Hyperv::Utils::Scvmm
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id)}
        #{scvmm.require_disk_snippet(id: hard_disk_drive_id)}
        $fogVhd = @(Get-SCVirtualHardDisk -VMMServer $script:FogVmmServer |
          Where-Object { $null -ne $fogDisk.Path -and $_.Path -eq $fogDisk.Path }) |
          Select-Object -First 1
        if ($null -eq $fogVhd) {
          Fog-ScvmmSentinel '#{scvmm::REFUSED}' "the disk drive answers no resizable hard disk"
          return
        }
        $null = Resize-SCVirtualHardDisk -VirtualHardDisk $fogVhd -Size #{scvmm.whole_number(size, 'size')}
        #{scvmm.require_disk_snippet(id: hard_disk_drive_id)}
        $fogOut = [PSCustomObject]@{ hard_disk_drive = $fogDisk | Select-Object #{scvmm::SCVMM_DISK_FIELDS} }
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body)[:hard_disk_drive]
    end
  end

  class Mock
    def expand_scvmm_vm_hard_disk_drive(**_args)
      handle_mock_response(_method: 'expand_scvmm_vm_hard_disk_drive')
    end
  end
end
