# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def remove_vm_dvd_drive(id:, vm_id:, computer_name: nil, **options)
      run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          ['$DVD = $VM | Get-VMDvdDrive', { _by_id: id }],
          ['$DVD | Remove-VMDvdDrive', options]
        ],
        skip_json: true,
        target_computer: computer_name,
        retryable: false
      )
    end
  end

  # The mocked service raises MockNotImplemented for a request without a fixture, so this one
  # answers nothing.
  class Mock
    def remove_vm_dvd_drive(**options)
      requires options, :id, :vm_id

      nil
    end
  end
end
