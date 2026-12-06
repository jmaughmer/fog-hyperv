# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def get_vm_dvd_drive(vm_id:, computer_name: nil, **options)
      # The collection's get rides _by_id:, the model's reload rides id: —
      # one fold, so neither shape collides with the explicit keyword below.
      by_id = options.delete(:id) || options.delete(:_by_id)

      run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          ['$VM | Get-VMDvdDrive', { _by_id: by_id, **options }]
        ],
        target_computer: computer_name
      )
    end
  end

  class Mock
    # Real scopes with Get-VMDvdDrive -Id when the caller named a drive (the
    # model's reload passes id:, the collection's get passes _by_id:) and
    # answers every drive of the VM otherwise — a multi-DVD machine is not
    # truncated to its first drive by an unfiltered read.
    def get_vm_dvd_drive(**options)
      requires options, :vm_id

      wanted = options[:id] || options[:_by_id]
      rows = handle_mock_response(**options).select do |row|
        next false unless row[:vm_id].to_s.casecmp(options[:vm_id].to_s).zero?

        wanted.nil? || row[:id].to_s.casecmp(wanted.to_s).zero?
      end
      # The host pipeline answers nil, one bare row, or every row — the mock
      # mirrors all three shapes, and an unfiltered read never truncates a
      # multi-drive machine to its first drive.
      return nil if rows.empty?
      return rows.first if rows.size == 1

      rows
    end
  end
end
