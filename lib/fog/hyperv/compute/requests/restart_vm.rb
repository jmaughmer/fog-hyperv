# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def restart_vm(id:, computer_name: nil, **options)
      run_vm_cmdlist(id, ['$VM | Restart-VM', { force: true, **options }],
                     skip_json: true, target_computer: computer_name, retryable: false)
    end
  end

  class Mock
    def restart_vm(**_)
      true
    end
  end
end
