# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def new_vm_switch(name:, computer_name: nil, **options)
      # A private switch has a -SwitchType and no adapter, the others have an adapter.
      requires_one options, :net_adapter_name, :net_adapter_interface_description, :switch_type

      run_cmd 'New-VMSwitch', _target_computer: computer_name, _retryable: false, name: name, **options
    end
  end
end
