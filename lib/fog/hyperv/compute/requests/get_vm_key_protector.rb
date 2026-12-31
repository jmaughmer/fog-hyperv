# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Retrieve the key protector (TPM) for a VM
    def get_vm_key_protector(vm_id:, computer_name: nil, **options)
      run_vm_cmdlist(vm_id, ['$VM | Get-VMKeyProtector', options], target_computer: computer_name)
    end
  end
end
