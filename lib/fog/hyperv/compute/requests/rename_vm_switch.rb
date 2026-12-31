# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Rename-VMSwitch accepts no -Id, so the switch is looked up and piped.
    def rename_vm_switch(id:, new_name:, computer_name: nil, **options)
      run_cmdlist(
        [
          ['$Switch = Get-VMSwitch', { _by_id: id }],
          ['$Switch | Rename-VMSwitch', { new_name: new_name, **options }]
        ],
        target_computer: computer_name,
        skip_json: true,
        retryable: false
      )
    end
  end
end
