# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The removal: the checkpoint guard refuses BEFORE any mutation when the
    # machine carries checkpoints and the caller has not forced (composed in
    # Ruby — a forced removal carries no dead clause), a non-off machine is
    # stopped through the parameter set its status rides (Saved ->
    # DiscardSavedState, live -> Force; separate sets, measured), and the
    # removal releases the cluster role, the VHDs, and the MAC/IP pool grants.
    # The guard derives from VMCheckpoints (the object has no HasCheckpoints)
    # and the mutating verbs carry no -VMMServer — the wire proves it.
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
