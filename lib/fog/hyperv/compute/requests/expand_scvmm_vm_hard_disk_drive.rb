# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The SCVMM disk expansion: the drive resolves inside the machine, the
    # size validates as whole GiB (the wire's unit), and the drive's own
    # VirtualHardDisk join carries the current size — a drive that is already
    # at or above the target refuses, never shrinks. Expand-SCVirtualDiskDrive
    # takes the drive object and the GB target and NO server parameter
    # (measured); Resize-SCVirtualHardDisk does not exist on this surface at
    # all (Stage 0-measured). The answer is the re-read drive row.
    # @param id [String] the VMId or SCVMM ID of the machine
    # @param hard_disk_drive_id [String] the drive's SCVMM GUID
    # @param size [Integer] the new size in bytes (whole GiB)
    # @param scvmm_id [String,nil] the SCVMM-ID hint identity when id is blank
    # @return [Hash] the drive row after the expansion
    def expand_scvmm_vm_hard_disk_drive(id:, hard_disk_drive_id:, size:, scvmm_id: nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      bytes = scvmm.whole_number(size, 'size')
      raise ArgumentError, 'size must be a whole number of bytes' if bytes.nil? || !bytes.positive?
      raise ArgumentError, "size must be whole GiB, not #{size.inspect}" unless (bytes % 1_073_741_824).zero?

      gb = bytes / 1_073_741_824
      resolve_id = id.to_s.strip.empty? ? scvmm_id : id
      body = <<~PS
        #{scvmm.require_vm_snippet(id: resolve_id)}
        #{scvmm.require_disk_snippet(id: hard_disk_drive_id)}
        if ($null -ne $fogDisk.VirtualHardDisk -and $fogDisk.VirtualHardDisk.Size -ge #{bytes}) {
          Fog-ScvmmSentinel '#{scvmm::REFUSED}' 'the drive already holds the requested size — the expand never shrinks'
          return
        }
        $null = Expand-SCVirtualDiskDrive -VirtualDiskDrive $fogDisk -VirtualHardDiskSizeGB #{gb}
        #{scvmm.require_disk_snippet(id: hard_disk_drive_id)}
        $fogOut = [PSCustomObject]@{ hard_disk_drive = $fogDisk | Select-Object #{scvmm::SCVMM_DISK_FIELDS} }
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body)[:hard_disk_drive]
    end
  end

  class Mock
    def expand_scvmm_vm_hard_disk_drive(**args)
      requires args, :id, :hard_disk_drive_id, :size

      handle_mock_response(_method: 'expand_scvmm_vm_hard_disk_drive')
    end
  end
end
