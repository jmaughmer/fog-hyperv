# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # rubocop:disable Metrics/ParameterLists -- the wire contract names every parameter
    # The SCVMM disk add: New-SCVirtualDiskDrive on the VM set — bus, lun,
    # controller type, path, and size all named by the caller — answering the
    # created drive row. The storage classification / CSV choice is the
    # caller's path decision; the request carries it, never invents it.
    # @param id [String] the VMId or SCVMM ID of the machine
    # @return [Hash] the created drive row
    def add_scvmm_vm_hard_disk_drive(id:, bus:, lun:, path:, size: nil, controller_type: nil, name: nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      parts = ["-Bus #{scvmm.whole_number(bus, 'bus')}", "-Lun #{scvmm.whole_number(lun, 'lun')}"]
      parts << "-ControllerType #{Fog::Hyperv::Utils::PsQuote.quote(controller_type.to_s)}" if controller_type
      parts << "-Path #{Fog::Hyperv::Utils::PsQuote.quote(path.to_s)}" if path
      parts << "-Size #{scvmm.whole_number(size, 'size')}" if size
      parts << "-Name #{Fog::Hyperv::Utils::PsQuote.quote(name.to_s)}" if name
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id)}
        $fogDisk = New-SCVirtualDiskDrive -VM $fogVM -VMMServer $script:FogVmmServer #{parts.join(' ')}
        $fogOut = [PSCustomObject]@{ hard_disk_drive = $fogDisk | Select-Object #{scvmm::SCVMM_DISK_FIELDS} }
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body)[:hard_disk_drive]
    end
    # rubocop:enable Metrics/ParameterLists
  end

  class Mock
    def add_scvmm_vm_hard_disk_drive(**_args)
      handle_mock_response(_method: 'add_scvmm_vm_hard_disk_drive')
    end
  end
end
