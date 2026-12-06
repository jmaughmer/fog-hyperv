# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def get_vm_switch(computer_name: nil, **options)
      # Get-VMSwitch has a native -Id parameter set (alias SwitchId): a switch
      # lookup rides it instead of enumerating every switch and filtering
      # after the cmdlet. A nil id drops out of the splat, so the bare listing
      # stays bare.
      run_cmd 'Get-VMSwitch', _target_computer: computer_name, **options
    end
  end
end
