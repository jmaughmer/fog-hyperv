# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def add_vm_dvd_drive(vm_id:, computer_name: nil, **options)
      run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          ['$VM | Add-VMDvdDrive', { passthru: true, **options }]
        ],
        target_computer: computer_name,
        retryable: false
      )
    end
  end

  # Answers the drive of the read fixture, without media, so there is no second fixture to keep
  # in step. A caller that needs the new state reads it again.
  class Mock
    def add_vm_dvd_drive(**options)
      requires options, :vm_id

      handle_mock_response(_method: 'get_vm_dvd_drive', **options)
        .find { |row| row[:vm_id].casecmp(options[:vm_id].to_s).zero? }
    end
  end
end
