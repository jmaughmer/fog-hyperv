# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The SCVMM checkpoint list: one machine's checkpoints in ONE shell. The
    # timestamp projects as an ISO string — the legacy /Date(ms)/ JSON form
    # decodes as a raw string in this gem.
    # @return [Array<Hash>] the checkpoint rows
    def get_scvmm_vm_checkpoints(id:, scvmm_id: nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id, scvmm_id: scvmm_id)}
        $fogFields = @(
          'ID', 'Name', 'Description',
          @{Name='AddedTime';Expression={ if ($null -ne $_.AddedTime) { $_.AddedTime.ToString('o') } else { $null } }}
        )
        $fogOut = [PSCustomObject]@{
          checkpoints = @(Get-SCVMCheckpoint -VM $fogVM -VMMServer $script:FogVmmServer | Select-Object $fogFields)
        }
        Fog-ScvmmJson $fogOut
      PS
      Fog::Hyperv.wrap_rows(run_scvmm_script(body, retryable: true)[:checkpoints])
    end
  end

  class Mock
    def get_scvmm_vm_checkpoints(**args)
      requires args, :id
      Fog::Hyperv.wrap_rows(handle_mock_response(_method: 'get_scvmm_vm_checkpoints'))
    end
  end
end
