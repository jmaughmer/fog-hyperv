# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The write and its fresh re-read ride one shell; -Passthru answers the drive as it
    # was BEFORE the change, so it is dropped and the list closes with the read returned.
    def set_vm_dvd_drive(id:, vm_id:, computer_name: nil, **options)
      options.delete(:passthru)
      return_fields = options.delete(:_return_fields)
      run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          ['$DVD = $VM | Get-VMDvdDrive', { _by_id: id }],
          ['$DVD | Set-VMDvdDrive', options],
          ['$DVD = $VM | Get-VMDvdDrive', { _by_id: id, _return_fields: return_fields }]
        ],
        target_computer: computer_name
      )
    end
  end

  # Answers the fixture drive unchanged; an unknown drive Id answers nil (Real raises
  # there, where the null $DVD fails the piped Set-VMDvdDrive binding).
  class Mock
    def set_vm_dvd_drive(**options)
      requires options, :id, :vm_id

      handle_mock_response(_method: 'get_vm_dvd_drive', **options).find do |candidate|
        candidate[:vm_id].casecmp(options[:vm_id].to_s).zero? &&
          candidate[:id].to_s.casecmp(options[:id].to_s).zero?
      end
    end
  end
end
