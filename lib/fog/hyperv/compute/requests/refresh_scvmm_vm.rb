# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The refresh verb: Read-SCVirtualMachine re-syncs SCVMM's model of the
    # machine after a direct Hyper-V node mutation (the hybrid bootdisk seam
    # calls it after attach and, best-effort, after eject), and the answer is
    # the re-resolved, model-mapped row SCVMM now vouches for.
    # @return [Hash] the mapped VM row after the refresh
    def refresh_scvmm_vm(id:, scvmm_id: nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id, scvmm_id: scvmm_id)}
        $fogRead = Read-SCVirtualMachine -VM $fogVM
        if ($null -eq $fogRead) {
          #{scvmm.vm_lookup_snippet(id: id, scvmm_id: scvmm_id).strip}
        }
        else {
          $fogVM = $fogRead
        }
        $fogOut = [PSCustomObject]@{ vm = $fogVM | Select-Object #{scvmm::SCVMM_VM_FIELDS} }
        Fog-ScvmmJson $fogOut
      PS
      scvmm.vm_row(run_scvmm_script(body, retryable: true)[:vm])
    end
  end

  class Mock
    # The fixture answers the same mapped-row shape — the refresh path reads
    # it with no machine behind the client.
    def refresh_scvmm_vm(**args)
      requires args, :id

      reply = handle_mock_response(_method: 'refresh_scvmm_vm')
      Fog::Hyperv::Utils::Scvmm.vm_row(reply[:vm])
    end
  end
end
