# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Remove-VMSwitch accepts no -Id, so the switch is looked up and piped.
    def remove_vm_switch(id:, computer_name: nil, **options)
      run_cmdlist(
        [
          ['$Switch = Get-VMSwitch', { _by_id: id }],
          ['$Switch | Remove-VMSwitch', { force: true, **options }]
        ],
        target_computer: computer_name,
        skip_json: true,
        retryable: false
      )
    end
  end
end
