# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The write and its fresh read ride ONE shell: Set-VMDvdDrive -Passthru
    # answers the drive as it was BEFORE the change (measured), so every
    # caller that needed the after state was opening a second shell for a
    # Get. The re-read is now the list's last statement, and the request's
    # answer is that fresh read — the only host answer that describes the
    # write. The passthru flag is dropped rather than left on: as a middle
    # statement of the list its object would print into the stdout the last
    # statement's JSON has to arrive in clean.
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

  # What -Passthru answers is the drive as it was BEFORE the change (measured:
  # an eject answered the file the eject had just released, while the next
  # fresh read of the same drive already answered it gone). That is why Real
  # left the passthru off and closed the list with a fresh read of the drive:
  # the request's answer is the after-state, in the write's own shell. The
  # Mock answers the fixture drive unchanged — it does not "reflect the
  # caller's -Path" either, a politeness no real host makes — and the model
  # merges whatever answer it gets.
  #
  # A drive Id the VM does not have answers nil. The Real raises there: the Id
  # filter is a Where-Object over Get-VMDvdDrive rather than a -Id the cmdlet
  # answers itself, so a drive the VM does not have leaves $DVD null and the
  # piped Set-VMDvdDrive fails binding that null input under Stop. A Mock that
  # raised the same thing would need a transport error to say "no such drive",
  # and the callers that matter already branch on nil from the read path.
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
