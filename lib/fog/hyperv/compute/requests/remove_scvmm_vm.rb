# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The removal: the checkpoint guard refuses BEFORE any mutation when the
    # machine carries checkpoints and the caller has not forced, a running
    # machine is stopped first, and the removal releases the cluster role,
    # the VHDs, and the Static MAC/IP pool grants with it.
    # The guard derives from VMCheckpoints (the object has no HasCheckpoints)
    # and the mutating verbs carry no -VMMServer (measured).
    # @param force [Boolean] remove a machine that carries checkpoints too
    # @param delete_vhd [Boolean] take the disks (false keeps them; the live cmdlet removes files by DEFAULT)
    # @return [Hash] the removal verdict
    def remove_scvmm_vm(id:, force: false, delete_vhd: false)
      scvmm = Fog::Hyperv::Utils::Scvmm
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id)}
        if (@($fogVM.VMCheckpoints | Where-Object { $_ }).Count -gt 0 -and #{force ? '$false' : '$true'}) {
          Fog-ScvmmSentinel '#{scvmm::REFUSED}' "the virtual machine carries checkpoints; force the removal or take the checkpoints first"
          return
        }
        if ($fogVM.Status -match 'Running|Starting') {
          $null = Stop-SCVirtualMachine -VM $fogVM
        }
        $null = Remove-SCVirtualMachine -VM $fogVM#{' -SkipFileRemoval' unless delete_vhd}
        $fogOut = [PSCustomObject]@{ removed = $true; name = $fogVM.Name }
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body)
    end
  end

  class Mock
    def remove_scvmm_vm(**_args)
      handle_mock_response(_method: 'remove_scvmm_vm')
    end
  end
end
