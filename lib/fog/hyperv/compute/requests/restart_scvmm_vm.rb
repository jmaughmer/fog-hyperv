# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The reset verb: Reset-SCVirtualMachine is a hard power cycle — the
    # direct-mode restart twin, never a guest ACPI shutdown.
    # @return [Hash] the restart verdict
    def restart_scvmm_vm(id:, scvmm_id: nil)
      run_scvmm_script(Fog::Hyperv::Utils::Scvmm.power_verb_body(id: id, verb: 'Reset-SCVirtualMachine',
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
