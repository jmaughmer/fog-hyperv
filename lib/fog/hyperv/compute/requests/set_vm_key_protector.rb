# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def set_vm_key_protector(vm_id:, computer_name: nil, **options)
      run_vm_cmdlist(vm_id, ['$VM | Set-VMKeyProtector', options], target_computer: computer_name, skip_json: true)
    end
  end
end
