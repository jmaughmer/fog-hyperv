# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/dvd_media'

    def add_vm_hard_disk_drive(vm_id:, computer_name: nil, **options)
      write_stmt = build_pscall('$HDD = $VM | Add-VMHardDiskDrive', _to_json: false, _ps_version: 5,
                                                                    passthru: true, error_action: 'Stop', **options)
      proof_stmt = '$HDD = @($VM | Get-VMHardDiskDrive) | Where-Object { $fogBefore -notcontains ' \
                   '[string]$_.Id } | Select-Object -Last 1; if ($null -eq $HDD) { ' \
                   "throw 'add_vm_hard_disk_drive failed: added drive not found on re-read' }"
      run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          ['$fogBefore = @($VM | Get-VMHardDiskDrive | ForEach-Object { [string]$_.Id })', {}],
          [Fog::Hyperv::Utils::DvdMedia.clustered_mutate(write_stmt, proof_stmt), {}],
          ['$HDD', { _return_fields: options[:_return_fields] }]
        ],
        target_computer: computer_name,
        retryable: false
      )
    end
  end
end
