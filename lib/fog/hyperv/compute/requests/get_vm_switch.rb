# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def get_vm_switch(computer_name: nil, **options)
      # Get-VMSwitch looks up an -Id itself. Without an id it lists every switch.
      run_cmd 'Get-VMSwitch', _target_computer: computer_name, **options
    end
  end
end
