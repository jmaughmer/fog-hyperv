# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def new_vm_switch(name:, computer_name: nil, **options)
      # New-VMSwitch's Private set takes -SwitchType with no adapter; the
      # External/Internal sets take an adapter. At least one route must ride.
      requires_one options, :net_adapter_name, :net_adapter_interface_description, :switch_type

      run_cmd 'New-VMSwitch', _target_computer: computer_name, _retryable: false, name: name, **options
    end
  end
end
