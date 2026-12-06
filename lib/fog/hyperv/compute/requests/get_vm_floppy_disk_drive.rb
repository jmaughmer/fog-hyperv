# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def get_vm_floppy_disk_drive(vm_id:, computer_name: nil, **options)
      # The collection's get rides _by_id:, the model's reload rides id: —
      # one fold, so neither shape collides with the explicit keyword below.
      by_id = options.delete(:id) || options.delete(:_by_id)
      run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          ['$VM | Get-VMFloppyDiskDrive', { _by_id: by_id, **options }]
        ],
        target_computer: computer_name
      )
    end
  end
end
