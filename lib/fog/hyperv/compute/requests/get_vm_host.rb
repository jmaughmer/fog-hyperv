# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def get_vm_host(computer_name: nil, **options)
      run_cmd 'Get-VMHost', _target_computer: computer_name, **options
    end
  end

  class Mock
    # Get-VMHost answers for the machine that -ComputerName names, so the mock answers only that
    # host.
    def get_vm_host(**args)
      data = handle_mock_response(_method: 'get_vm_host', **args)
      name = args[:computer_name] || args[:name]
      data = data.select { |host| host[:name].casecmp(name.to_s).zero? } if name
      data
    end
  end
end
