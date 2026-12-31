# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Removes the machine with its cluster role, its pool addresses and, on request, its disks.
    # A machine with checkpoints is refused before any change unless forced. A running or saved
    # machine is stopped first.
    # @param force [Boolean] remove a machine that carries checkpoints too
    # @param delete_vhd [Boolean] take the disks (false keeps them; the live cmdlet removes files by DEFAULT)
    # @return [Hash] the removal verdict
    def remove_scvmm_vm(id:, force: false, delete_vhd: false, scvmm_id: nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      checkpoint_guard =
        if force
          ''
        else
          <<~GUARD
            if (@($fogVM.VMCheckpoints | Where-Object { $_ }).Count -gt 0) {
              Fog-ScvmmSentinel '#{scvmm::REFUSED}' "the virtual machine carries checkpoints; force the removal or take the checkpoints first"
              return
            }
          GUARD
        end
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id, scvmm_id: scvmm_id)}
        #{checkpoint_guard}
        if ("$($fogVM.Status)" -match 'Saved') {
          $null = Stop-SCVirtualMachine -VM $fogVM -DiscardSavedState
        } elseif ("$($fogVM.Status)" -match 'Running|Starting|Paused') {
          $null = Stop-SCVirtualMachine -VM $fogVM -Force
        }
        $null = Remove-SCVirtualMachine -VM $fogVM#{' -SkipFileRemoval' unless delete_vhd}
        $fogOut = [PSCustomObject]@{ removed = $true; name = $fogVM.Name }
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body)
    end
  end

  class Mock
    def remove_scvmm_vm(**args)
      requires args, :id

      handle_mock_response(_method: 'remove_scvmm_vm')
    end
  end
end
