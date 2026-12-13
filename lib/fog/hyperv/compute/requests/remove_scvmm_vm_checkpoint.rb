# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The SCVMM checkpoint removal: the machine resolves, the checkpoint
    # resolves by ID (a miss answers the named sentinel — zero changes), and
    # the remover rides the checkpoint object with NO server parameter (the
    # measured shape). Unretryable: a repeated remove must never re-run.
    # @return [Hash] { removed: true }
    def remove_scvmm_vm_checkpoint(id:, checkpoint_id:, scvmm_id: nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      quoted_cp = Fog::Hyperv::Utils::PsQuote.quote(checkpoint_id.to_s)
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id, scvmm_id: scvmm_id)}
        $fogCp = @(Get-SCVMCheckpoint -VM $fogVM -VMMServer $script:FogVmmServer |
          Where-Object { [string]$_.ID -ieq #{quoted_cp} }) | Select-Object -First 1
        if ($null -eq $fogCp) {
          #{scvmm.not_found_sentinel('checkpoint', checkpoint_id)}
          return
        }
        $null = Remove-SCVMCheckpoint -VMCheckpoint $fogCp
        $fogOut = [PSCustomObject]@{ removed = $true }
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body, retryable: false)
    end
  end

  class Mock
    def remove_scvmm_vm_checkpoint(**args)
      requires args, :id
      requires args, :checkpoint_id
      handle_mock_response(_method: 'remove_scvmm_vm_checkpoint').first
    end
  end
end
