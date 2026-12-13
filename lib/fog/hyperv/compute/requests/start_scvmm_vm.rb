# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The power-on verb: Start-SCVirtualMachine on the resolved machine (the
    # D3 rule — either GUID). The hybrid bootdisk seam routes its ride
    # power-on through this request.
    # @return [Hash] the start verdict
    def start_scvmm_vm(id:, scvmm_id: nil)
      run_scvmm_script(Fog::Hyperv::Utils::Scvmm.power_verb_body(id: id, verb: 'Start-SCVirtualMachine',
                                                                 verdict: 'started', scvmm_id: scvmm_id))
    end
  end

  class Mock
    def start_scvmm_vm(**args)
      requires args, :id

      handle_mock_response(_method: 'start_scvmm_vm')
    end
  end
end
