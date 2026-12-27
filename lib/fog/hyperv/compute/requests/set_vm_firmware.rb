# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def set_vm_firmware(vm_id:, computer_name: nil, **options)
      run_vm_cmdlist(vm_id, ['$VM | Set-VMFirmware', { passthru: true, **options }], target_computer: computer_name)
    end
  end
end
