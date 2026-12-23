# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/dvd_media'

    def add_vm_network_adapter(computer_name: nil, **options)
      requires_one options, :vm_id, :management_os
      management_os = options.delete :management_os
      vm_id = options.delete :vm_id

      # Management routes first: a real management adapter carries the
      # all-zero VMId truthy, so branching on vm_id alone dials Get-VM with it.
      # A retry of an add duplicates the adapter: no retry on either arm.
      # Management routes first, through the shared routing decision.
      if nic_management_route?(vm_id: vm_id, management_os: management_os)
        run_cmd('Add-VMNetworkAdapter', _target_computer: computer_name, management_os: true, passthru: true,
                                        _retryable: false, **options)
      else
        write_stmt = build_pscall('$NIC = $VM | Add-VMNetworkAdapter', _to_json: false, _ps_version: 5,
                                                                       _always_include: %i[is_legacy],
                                                                       passthru: true, error_action: 'Stop', **options)
        proof_stmt = '$NIC = @($VM | Get-VMNetworkAdapter) | Where-Object { $fogBefore -notcontains ' \
                     '[string]$_.Id } | Select-Object -Last 1; if ($null -eq $NIC) { ' \
                     "throw 'add_vm_network_adapter failed: added adapter not found on re-read' }"
        run_cmdlist(
          [
            ['$VM = Get-VM', { id: vm_id }],
            ['$fogBefore = @($VM | Get-VMNetworkAdapter | ForEach-Object { [string]$_.Id })', {}],
            [Fog::Hyperv::Utils::DvdMedia.clustered_mutate(write_stmt, proof_stmt), {}],
            ['$NIC', { _return_fields: options[:_return_fields] }]
          ],
          target_computer: computer_name,
          retryable: false
        )
      end
    end
  end
end
