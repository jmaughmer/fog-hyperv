# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # -Name is mandatory in every parameter set and none of the switch writes
    # accepts -Id: the target rides as the piped object — Get-VMSwitch filtered
    # by Id, then $Switch | the write — the shape the NIC family always rode.
    # A bare `Rename-VMSwitch @Args` fails parameter binding on every real host.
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
