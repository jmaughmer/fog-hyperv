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

  # Add-VMDvdDrive is -Passthru, so its answer is the drive it made. The read
  # path's fixture already carries that shape, so this reads it instead of
  # growing a near-identical JSON file: a second copy would be free to disagree
  # with the read about what a drive looks like.
  #
  # The Mocked add answers the fixture drive with no media — the drive appears
  # with an Id, and Set-VMDvdDrive is what puts a file in it. The -Path form's
  # answer is not pinned down, so the Mock invents nothing for it: the fixture
  # drive comes back unchanged, and a caller that needs the after state re-reads
  # — the rule every other Mocked drive answer follows. The Id is the fixture
  # drive's rather than a freshly minted GUID: an invented identity is one no
  # host recognises, which is worse than reusing one the caller can follow up.
  class Mock
    def add_vm_dvd_drive(**options)
      requires options, :vm_id

      handle_mock_response(_method: 'get_vm_dvd_drive', **options)
        .find { |row| row[:vm_id].casecmp(options[:vm_id].to_s).zero? }
    end
  end
end
