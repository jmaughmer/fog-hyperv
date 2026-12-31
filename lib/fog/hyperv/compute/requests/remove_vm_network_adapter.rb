# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/dvd_media'

    def remove_vm_network_adapter(id:, computer_name: nil, **options)
      requires_one options, :vm_id, :management_os
      management_os = options.delete :management_os
      vm_id = options.delete :vm_id

      cmdlist = nic_selector_cmdlist(id: id, vm_id: vm_id, management_os: management_os)
      if nic_management_route?(vm_id: vm_id, management_os: management_os)
        cmdlist << ['$NIC | Remove-VMNetworkAdapter', options]
      else
        write_stmt = build_pscall('$NIC | Remove-VMNetworkAdapter', _to_json: false, _ps_version: 5,
                                                                    error_action: 'Stop', **options)
        proof_stmt = 'if (@($VM | Get-VMNetworkAdapter | Where-Object { [string]$_.Id -eq [string]$NIC.Id })' \
                     ".Count -gt 0) { throw 'remove_vm_network_adapter failed: adapter still present on re-read' }"
        cmdlist << [Fog::Hyperv::Utils::DvdMedia.clustered_mutate(write_stmt, proof_stmt), {}]
      end

      run_cmdlist(
        cmdlist,
        skip_json: true,
        target_computer: computer_name,
        retryable: false
      )
    end
  end
end
