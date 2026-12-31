# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # No switch cmdlet accepts -Id, so the switch is piped in. The answered row is merged back.
    def set_vm_switch(id:, computer_name: nil, **options)
      run_cmdlist(
        [
          ['$Switch = Get-VMSwitch', { _by_id: id }],
          ['$Switch | Set-VMSwitch', { passthru: true, **options }]
        ],
        target_computer: computer_name
      )
    end
  end
end
