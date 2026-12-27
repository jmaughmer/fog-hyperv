# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def get_vm_integration_service(vm_id:, computer_name: nil, **options)
      run_vm_cmdlist(vm_id, ['$VM | Get-VMIntegrationService', options], target_computer: computer_name)
    end
  end
end
