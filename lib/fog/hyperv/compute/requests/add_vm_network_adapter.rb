# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def add_vm_network_adapter(computer_name: nil, **options)
      requires_one options, :vm_id, :management_os
      management_os = options.delete :management_os
      vm_id = options.delete :vm_id

      # Management routes first: a real management adapter carries the
      # all-zero VMId truthy, so branching on vm_id alone dials Get-VM with it.
      if management_os || vm_id.to_s.downcase == Fog::Hyperv::MANAGEMENT_OS_VM_ID
        run_cmd('Add-VMNetworkAdapter', _target_computer: computer_name, management_os: true, passthru: true, **options)
      else
        run_cmdlist(
          [
            ['$VM = Get-VM', { id: vm_id }],
            ['$VM | Add-VMNetworkAdapter', { _always_include: %i[is_legacy], passthru: true, **options }]
          ],
          target_computer: computer_name
        )
      end
    end
  end
end
