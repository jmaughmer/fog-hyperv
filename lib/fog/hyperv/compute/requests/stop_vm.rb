# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # scvmm_id only helps an SCVMM client find the machine; direct mode does not use it.
    def stop_vm(id:, computer_name: nil, scvmm_id: nil, **options) # rubocop:disable Lint/UnusedMethodArgument
      run_vm_cmdlist(id, ['$VM | Stop-VM', { force: true, **options }],
                     skip_json: true, target_computer: computer_name)
    end
  end

  class Mock
    def stop_vm(**_)
      true
    end
  end
end
