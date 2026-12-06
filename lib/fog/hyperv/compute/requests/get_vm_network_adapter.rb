# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def get_vm_network_adapter(computer_name: nil, **options)
      requires_one options, :vm_id, :all, :management_os

      id = options.delete :id
      management_os = options.delete :management_os
      vm_id = options.delete :vm_id

      # Management routes first: a real management adapter carries the
      # all-zero VMId truthy, so branching on vm_id alone dials Get-VM with it.
      if management_os || vm_id.to_s.downcase == Fog::Hyperv::MANAGEMENT_OS_VM_ID
        run_cmd 'Get-VMNetworkAdapter', _by_id: id, _target_computer: computer_name, management_os: true, **options
      elsif vm_id
        options.delete :all
        run_cmdlist(
          [
            ['$VM = Get-VM', { id: vm_id }],
            ['$VM | Get-VMNetworkAdapter', { _by_id: id, **options }]
          ],
          target_computer: computer_name
        )
      else
        run_cmd 'Get-VMNetworkAdapter', _by_id: id, _target_computer: computer_name, **options
      end
    end
  end

  class Mock
    def get_vm_network_adapter(**args)
      requires_one args, :vm_name, :all, :management_os

      data = handle_mock_response(**args)
      if args[:all]
        data
      elsif args[:vm_name]
        data.find { |i| i[:vm_name].casecmp(args[:vm_name]).zero? }
      elsif args[:management_os]
        data.find { |i| i[:is_management_os] }
      end
    end
  end
end
