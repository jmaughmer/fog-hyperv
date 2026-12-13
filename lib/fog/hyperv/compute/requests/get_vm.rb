# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # -ComputerName makes the endpoint machine re-authenticate and hop on to
    # the target, and that delegated credential does not survive WinRM's
    # double-hop restriction: a cross-node read answered AccessDenied. Naming
    # the target to run_cmd dials that machine directly — same caller, same
    # answer, no second hop.
    def get_vm(computer_name: nil, **options)
      return scvmm_vm_list(options) if scvmm?

      run_cmd('Get-VM', _target_computer: computer_name, **options)
    end
  end

  class Mock
    # name and id filter together (a caller may pass both); the old sequential
    # .find chain turned the first match into a Hash and then called .find on
    # it, crashing on the second filter. One filtered read still answers the
    # first matching row — the bare-hash shape Get-VM -Name/-Id answers.
    # The SCVMM mode rides the Shared dispatch: the central listing answers,
    # a name/id routes directly to the single-VM lookup.
    def get_vm(**args)
      return scvmm_vm_list(args) if scvmm?

      data = handle_mock_response(**args)
      return data unless args[:name] || args[:id]

      rows = data.select do |v|
        (args[:name].nil? || v[:name].to_s.casecmp(args[:name].to_s).zero?) &&
          (args[:id].nil? || v[:id].to_s.casecmp(args[:id].to_s).zero?)
      end
      rows.first
    end
  end
end
