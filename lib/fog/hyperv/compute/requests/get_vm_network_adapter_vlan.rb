# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def get_vm_network_adapter_vlan(id:, computer_name: nil, **options)
      requires_one options, :vm_id, :management_os
      management_os = options.delete :management_os
      vm_id = options.delete :vm_id

      # Management routes first: a real management adapter carries the
      # all-zero VMId truthy, so branching on vm_id alone dials Get-VM with it.
      commands = []
      if management_os || vm_id.to_s.downcase == Fog::Hyperv::MANAGEMENT_OS_VM_ID
        commands << ['$NIC = Get-VMNetworkAdapter', { management_os: true, _by_id: id }]
      else
        commands += [
          ['$VM = Get-VM', { id: vm_id }],
          ['$NIC = $VM | Get-VMNetworkAdapter', { _by_id: id }]
        ]
      end
      commands << ['$NIC | Get-VMNetworkAdapterVlan', options]

      run_cmdlist(
        commands,
        target_computer: computer_name
      )
    end
  end

  class Mock
    def get_vm_network_adapter_vlan(**args)
      data = handle_mock_response(**args)
      if args[:vm_id]
        data.find { |i| i[:vm_id].casecmp(args[:vm_id]).zero? }
      elsif args[:management_os]
        data.find { |i| i[:is_management_os] }
      else
        data
      end
    end
  end
end
