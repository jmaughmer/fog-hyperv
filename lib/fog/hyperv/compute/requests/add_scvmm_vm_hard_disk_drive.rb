# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The SCVMM disk add, through the shared new-disk arguments: bus, lun, the
    # controller switch, the disk type, the file name and the size in MB.
    # @param id [String] the VMId or SCVMM ID of the machine
    # @return [Hash] the created drive row
    # rubocop:disable-next Metrics/ParameterLists -- the wire contract names every parameter
    def add_scvmm_vm_hard_disk_drive(id:, bus:, lun:, size:, file_name:,
                                     path: nil, controller_type: nil, storage_classification: nil, scvmm_id: nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      parts = scvmm.scvmm_disk_drive_args(
        bus: bus, lun: lun, controller_type: controller_type,
        path: path, file_name: file_name, size: size,
        storage_classification: storage_classification
      )
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id, scvmm_id: scvmm_id)}
        #{scvmm.scvmm_storage_classification_resolution(storage_classification)}
        $fogDisk = New-SCVirtualDiskDrive -VM $fogVM -VMMServer $script:FogVmmServer #{parts.join(' ')}
        $fogOut = [PSCustomObject]@{ hard_disk_drive = $fogDisk | Select-Object #{scvmm::SCVMM_DISK_FIELDS} }
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body)[:hard_disk_drive]
    end
  end

  class Mock
    def add_scvmm_vm_hard_disk_drive(**args)
      requires args, :id, :bus, :lun, :size, :file_name

      handle_mock_response(_method: 'add_scvmm_vm_hard_disk_drive')
    end
  end
end
