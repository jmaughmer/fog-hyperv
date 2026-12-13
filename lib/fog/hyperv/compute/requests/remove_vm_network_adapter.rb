# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def remove_vm_network_adapter(id:, computer_name: nil, **options)
      requires_one options, :vm_id, :management_os
      management_os = options.delete :management_os
      vm_id = options.delete :vm_id

      cmdlist = nic_selector_cmdlist(id: id, vm_id: vm_id, management_os: management_os)
      cmdlist << ['$NIC | Remove-VMNetworkAdapter', options]

      run_cmdlist(
        cmdlist,
        skip_json: true,
        target_computer: computer_name,
        retryable: false
      )
    end
  end
end
