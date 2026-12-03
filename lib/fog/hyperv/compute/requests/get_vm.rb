# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # -ComputerName makes the endpoint machine re-authenticate and hop on to
    # the target, and that delegated credential does not survive WinRM's
    # double-hop restriction: a cross-node read answered AccessDenied. Naming
    # the target to run_cmd dials that machine directly — same caller, same
    # answer, no second hop.
    def get_vm(computer_name: nil, **options)
      run_cmd('Get-VM', _target_computer: computer_name, **options)
    end
  end

  class Mock
    def get_vm(**args)
      data = handle_mock_response(**args)
      data = data.find { |v| v[:name].casecmp(args[:name]).zero? } if args[:name]
      data = data.find { |v| v[:id].casecmp(args[:id]).zero? } if args[:id]
      data
    end
  end
end
