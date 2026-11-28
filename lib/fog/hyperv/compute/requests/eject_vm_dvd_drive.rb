# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Take the media out of one DVD drive, addressed by its Id.
    #
    #   eject_vm_dvd_drive(vm_id: '1c51c4ee-...', id: 'Microsoft:416E49FD-...\\0\\1\\D')
    #
    # Its own request rather than a set_vm_dvd_drive call the caller assembles,
    # because ejecting is a different promise: Set-VMDvdDrive -Path $null on an
    # already-ejected drive succeeds and changes nothing, so a detach task that
    # retries after a partial failure (or after the host dropped the media on its
    # own) gets the same clean answer a second time. The request therefore reads
    # nothing about the drive's current state first — an existence or media check
    # would turn that retry into a false failure — and it names the drive by Id
    # rather than taking "the first drive", which is the same addressing rule
    # every other drive-scoped request here follows.
    #
    # The answer is a re-read of the drive, projected to the fields the drive
    # model reads — the shape its sibling set_vm_dvd_drive answers, and the
    # after state the caller actually wants. -Passthru was the old answer and
    # it was a lie of timing: measured on the lab node, it returns the drive as
    # it was BEFORE the eject (the file the eject had just released rode back in
    # it), so every caller needing the truth re-read the drive; the re-read now
    # rides the same shell and the same round trip, and the payload is the
    # model's field list, not the cmdlet's whole object. The _always_include is
    # not decoration: a nil argument is what the transport's arg filter drops,
    # and a dropped Path silently turns the eject into a no-op that passes the
    # still-mounted drive back — the PR-1 lab measurement saw exactly that
    # answer from the real host. Claiming the key carries the nil into the
    # rendered parameters, where it binds as -Path $null, which is the eject. A
    # drive Id the VM does not have leaves $DVD null — the Id filter is a
    # Where-Object over Get-VMDvdDrive, not a -Id the cmdlet answers — and the
    # piped Set-VMDvdDrive then fails binding that null input under Stop. That
    # is the honest refusal: eject "this drive" on a VM that never had it is a
    # caller error, not something to answer as already-done.
    def eject_vm_dvd_drive(id:, vm_id:, computer_name: nil, **_options)
      run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          ['$DVD = $VM | Get-VMDvdDrive', { _by_id: id }],
          ['$DVD | Set-VMDvdDrive', { _always_include: %i[path], path: nil }],
          ['$DVD = $VM | Get-VMDvdDrive',
           { _by_id: id, _return_fields: %i[id name vmname path controller_number controller_location] }]
        ],
        target_computer: computer_name
      )
    end
  end

  # The eject is a set with a fixed -Path $null followed by the same re-read,
  # so the Mock is the set's Mock and answers the fixture drive; a drive Id the
  # fixture does not carry answers nil like the set's does.
  class Mock
    def eject_vm_dvd_drive(**options)
      requires options, :id, :vm_id

      set_vm_dvd_drive(**options, path: nil)
    end
  end
end
