# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def disconnect_vm_network_adapter(id:, computer_name: nil, **options)
      requires_one options, :vm_id, :management_os
      management_os = options.delete :management_os
      vm_id = options.delete :vm_id

      # Management routes first: a real management adapter carries the
      # all-zero VMId truthy, so branching on vm_id alone dials Get-VM with it.
      cmdlist = []
      if management_os || vm_id.to_s.downcase == Fog::Hyperv::MANAGEMENT_OS_VM_ID
        cmdlist << ['$NIC = Get-VMNetworkAdapter', { _by_id: id, management_os: true }]
      else
        cmdlist += [
          ['$VM = Get-VM', { id: vm_id }],
          ['$NIC = $VM | Get-VMNetworkAdapter', { _by_id: id }]
        ]
      end
      cmdlist << ['$NIC | Disconnect-VMNetworkAdapter', options]

      run_cmdlist(cmdlist, skip_json: true, target_computer: computer_name)
    end
  end

  class Mock
    def disconnect_vm_network_adapter(*args); end
  end
end
