# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Restores one SCVMM checkpoint by id. An unknown id changes nothing. Never retried.
    # @return [Hash] { restored: true }
    def restore_scvmm_vm_checkpoint(id:, checkpoint_id:, scvmm_id: nil)
      unless checkpoint_id.to_s.match?(Fog::Hyperv::GUID_SHAPE)
        raise ArgumentError, 'restore_scvmm_vm_checkpoint needs a GUID checkpoint_id'
      end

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
        $null = Restore-SCVMCheckpoint -VMCheckpoint $fogCp
        $fogOut = [PSCustomObject]@{ restored = $true }
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body, retryable: false)
    end
  end

  class Mock
    def restore_scvmm_vm_checkpoint(**args)
      requires args, :id
      requires args, :checkpoint_id
      handle_mock_response(_method: 'restore_scvmm_vm_checkpoint').first
    end
  end
end
