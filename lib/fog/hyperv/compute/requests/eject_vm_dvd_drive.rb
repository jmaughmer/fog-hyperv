# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Take the media out of one DVD drive, addressed by its Id:
    #   eject_vm_dvd_drive(vm_id: '1c51c4ee-...', id: 'Microsoft:416E49FD-...\\0\\1\\D')
    # The null write rides the cluster media dance; the closing re-read proves it.
    # Answers a re-read of the drive.
    def eject_vm_dvd_drive(id:, vm_id:, computer_name: nil, **_options)
      require 'fog/hyperv/utils/dvd_media'

      run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          ['$DVD = $VM | Get-VMDvdDrive', { _by_id: id }],
          [Fog::Hyperv::Utils::DvdMedia.media_dance('$null', request: 'eject_vm_dvd_drive'), {}],
          ['$DVD = $VM | Get-VMDvdDrive',
           { _by_id: id, _return_fields: %i[id name vmname path controller_number controller_location] }]
        ],
        target_computer: computer_name
      )
    end
  end

  # The eject is the set with a fixed -Path $null plus the re-read, so the Mock is
  # the set's Mock.
  class Mock
    def eject_vm_dvd_drive(**options)
      requires options, :id, :vm_id

      set_vm_dvd_drive(**options, path: nil)
    end
  end
end
