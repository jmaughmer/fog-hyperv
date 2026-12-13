# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The compound show read: ONE shell answers the VM row (model-mapped, the
    # D3 rule) plus its SCVMM network adapters, hard disk drives, DVD drives,
    # and checkpoint count — the show page's sections, no lazy fan-out. A
    # machine the lookup cannot find raises Fog::Errors::NotFound.
    # @param id [String] the VMId or SCVMM ID to resolve
    # @return [Hash] vm, network_adapters, hard_drives, dvd_drives, checkpoints_count
    def get_scvmm_vm_display_summary(id:, scvmm_id: nil)
      reply = run_scvmm_script(scvmm_display_summary_body(id, scvmm_id), retryable: true)
      reply[:vm] = Fog::Hyperv::Utils::Scvmm.vm_row(reply[:vm])
      reply[:network_adapters] = Fog::Hyperv.wrap_rows(reply[:network_adapters]).map do |row|
        Fog::Hyperv::Utils::Scvmm.adapter_row(row)
      end
      reply
    end

    private

    def scvmm_display_summary_body(id, scvmm_id = nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      <<~PS
        #{scvmm.require_vm_snippet(id: id, scvmm_id: scvmm_id)}
        $fogCheckpoints = @(Get-SCVMCheckpoint -VM $fogVM -VMMServer $script:FogVmmServer)
        $fogOut = [PSCustomObject]@{
          vm = $fogVM | Select-Object #{scvmm::SCVMM_VM_FIELDS}
          network_adapters = @(Get-SCVirtualNetworkAdapter -VM $fogVM -VMMServer $script:FogVmmServer |
            Select-Object #{scvmm::SCVMM_ADAPTER_FIELDS})
          hard_drives = @(Get-SCVirtualDiskDrive -VM $fogVM -VMMServer $script:FogVmmServer |
            Select-Object #{scvmm::SCVMM_DISK_FIELDS})
          dvd_drives = @(Get-SCVirtualDVDDrive -VM $fogVM -VMMServer $script:FogVmmServer |
            Select-Object #{scvmm::SCVMM_DVD_FIELDS})
          checkpoints_count = $fogCheckpoints.Count
        }
        Fog-ScvmmJson $fogOut
      PS
    end
  end

  class Mock
    # The fixture answers the same compound shape with the mapped VM row —
    # the show page reads it with no machine behind the client.
    def get_scvmm_vm_display_summary(**args)
      requires args, :id

      reply = handle_mock_response(_method: 'get_scvmm_vm_display_summary')
      reply[:vm] = Fog::Hyperv::Utils::Scvmm.vm_row(reply[:vm])
      reply[:network_adapters] = Fog::Hyperv.wrap_rows(reply[:network_adapters]).map do |row|
        Fog::Hyperv::Utils::Scvmm.adapter_row(row)
      end
      reply
    end
  end
end
