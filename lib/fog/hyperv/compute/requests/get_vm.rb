# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Runs on the node itself. With -ComputerName the endpoint would have to hand the
    # credentials on, which WinRM does not do, and the read would answer AccessDenied.
    def get_vm(computer_name: nil, **options)
      return scvmm_vm_list(options) if scvmm?

      run_cmd('Get-VM', _target_computer: computer_name, **options)
    end
  end

  class Mock
    # Filters by name and id together and answers the first match, like Get-VM -Name/-Id.
    def get_vm(**args)
      return scvmm_vm_list(args) if scvmm?

      data = handle_mock_response(_method: 'get_vm', **args)
      return data unless args[:name] || args[:id]

      rows = data.select do |v|
        (args[:name].nil? || v[:name].to_s.casecmp(args[:name].to_s).zero?) &&
          (args[:id].nil? || v[:id].to_s.casecmp(args[:id].to_s).zero?)
      end
      rows.first
    end
  end
end
