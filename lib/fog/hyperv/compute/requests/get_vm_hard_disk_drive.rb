# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def get_vm_hard_disk_drive(vm_id:, computer_name: nil, **options)
      # The collection's get rides _by_id:, the model's reload rides id: —
      # one fold, so neither shape collides with the explicit keyword below.
      by_id = options.delete(:id) || options.delete(:_by_id)
      run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          ['$VM | Get-VMHardDiskDrive', { _by_id: by_id, **options }]
        ],
        target_computer: computer_name
      )
    end
  end

  class Mock
    # Real scopes with Get-VMHardDiskDrive -Id when the caller named a drive
    # and answers every drive of the VM otherwise; the mock mirrors both
    # shapes on the fixture's own VMId/Id keys.
    def get_vm_hard_disk_drive(**args)
      requires args, :vm_id

      wanted = args[:id] || args[:_by_id]
      rows = handle_mock_response(**args).select do |b|
        next false unless b[:vm_id].to_s.casecmp(args[:vm_id].to_s).zero?

        wanted.nil? || b[:id].to_s.casecmp(wanted.to_s).zero?
      end
      # The host pipeline answers nil, one bare row, or every row — the mock
      # mirrors all three shapes, and an unfiltered read never truncates a
      # multi-disk machine to its first disk.
      return nil if rows.empty?
      return rows.first if rows.size == 1

      rows
    end
  end
end
