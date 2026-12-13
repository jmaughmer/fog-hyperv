# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The power-off verb: Stop-SCVirtualMachine shuts the guest down; the
    # turn_off opt-in forces the hard power-off instead.
    # @param turn_off [Boolean] instant power off instead of ACPI shutdown
    # @return [Hash] the stop verdict
    def stop_scvmm_vm(id:, turn_off: false, scvmm_id: nil)
      verb = turn_off ? 'Stop-SCVirtualMachine -Force' : 'Stop-SCVirtualMachine'
      run_scvmm_script(Fog::Hyperv::Utils::Scvmm.power_verb_body(id: id, verb: verb, verdict: 'stopped',
                                                                 scvmm_id: scvmm_id))
    end
  end

  class Mock
    def stop_scvmm_vm(**args)
      requires args, :id

      handle_mock_response(_method: 'stop_scvmm_vm')
    end
  end
end
