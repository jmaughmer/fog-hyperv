# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def connect_vm_network_adapter(id:, computer_name: nil, **options)
      requires_one options, :vm_id, :management_os
      requires_one options, :switch_name, :switch_id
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
      if options[:switch_id]
        switch_id = options.delete :switch_id
        options.delete :switch_name
        cmdlist += [
          ['$Switch = Get-VMSwitch', { id: switch_id }],
          ['$NIC | Connect-VMNetworkAdapter -VMSwitch $Switch', options]
        ]
      else
        switch_name = options.delete :switch_name
        options.delete :switch_id
        cmdlist << ['$NIC | Connect-VMNetworkAdapter', { switch_name: switch_name, **options }]
      end

      run_cmdlist(cmdlist, skip_json: true, target_computer: computer_name)
    end
  end

  class Mock
    def connect_vm_network_adapter(*args); end
  end
end
