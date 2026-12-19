# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Reset-SCVirtualMachine is a hard power cycle. SCVMM has no restart through the
    # operating system, so graceful stops the machine that way and starts it again.
    # @return [Hash] the restart verdict
    def restart_scvmm_vm(id:, graceful: false, scvmm_id: nil)
      verbs = graceful ? %w[Stop-SCVirtualMachine Start-SCVirtualMachine] : 'Reset-SCVirtualMachine'
      run_scvmm_script(Fog::Hyperv::Utils::Scvmm.power_verb_body(id: id, verb: verbs,
                                                                 verdict: 'restarted', scvmm_id: scvmm_id))
    end
  end

  class Mock
    def restart_scvmm_vm(**args)
      requires args, :id

      handle_mock_response(_method: 'restart_scvmm_vm')
    end
  end
end
