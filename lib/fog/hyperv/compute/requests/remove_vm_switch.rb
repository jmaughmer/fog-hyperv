# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # -Name is mandatory in every parameter set and none of the switch writes
    # accepts -Id: the target rides as the piped object, never a bare
    # `Remove-VMSwitch @Args` (which fails parameter binding on every real host).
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
