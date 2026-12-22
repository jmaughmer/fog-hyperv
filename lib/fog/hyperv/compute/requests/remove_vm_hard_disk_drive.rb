# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/dvd_media'

    def remove_vm_hard_disk_drive(vm_id:, id:, computer_name: nil, **options)
      write_stmt = build_pscall('$HDD | Remove-VMHardDiskDrive', _to_json: false, _ps_version: 5,
                                                                 error_action: 'Stop', **options)
      proof_stmt = 'if (@($VM | Get-VMHardDiskDrive | Where-Object { [string]$_.Id -eq [string]$HDD.Id })' \
                   ".Count -gt 0) { throw 'remove_vm_hard_disk_drive failed: drive still present on re-read' }"
      run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          ['$HDD = $VM | Get-VMHardDiskDrive', { _by_id: id }],
          [Fog::Hyperv::Utils::DvdMedia.clustered_mutate(write_stmt, proof_stmt), {}]
        ],
        skip_json: true,
        target_computer: computer_name,
        retryable: false
      )
    end
  end
end
