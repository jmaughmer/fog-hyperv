# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # -Name is mandatory in every parameter set and none of the switch writes
    # accepts -Id: the target rides as the piped object, never a bare
    # `Set-VMSwitch @Args` (which fails parameter binding on every real host).
    # Unlike the rename and remove, the answered row is merged back, so the
    # JSON tail rides.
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
