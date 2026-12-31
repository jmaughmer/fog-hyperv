# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The power state of every machine in one read. The state is the enum name, and the id of an
    # unplaced machine is null.
    # @return [Array<Hash>] the state rows
    def get_scvmm_vm_states # rubocop:disable Naming/AccessorMethodName -- the contract names the read
      body = <<~PS
        $fogFields = @(
          @{Name='id';Expression={ if ($null -ne $_.VMId) { [string]$_.VMId } else { $null } }},
          @{Name='scvmm_id';Expression={ if ($null -ne $_.ID) { [string]$_.ID } else { $null } }},
          @{Name='state';Expression={ "$($_.Status)" }}
        )
        $fogOut = [PSCustomObject]@{
          states = @(Get-SCVirtualMachine -VMMServer $script:FogVmmServer | Select-Object $fogFields)
        }
        Fog-ScvmmJson $fogOut
      PS
      Fog::Hyperv.wrap_rows(run_scvmm_script(body, retryable: true)[:states])
    end
  end

  class Mock
    def get_scvmm_vm_states # rubocop:disable Naming/AccessorMethodName -- the contract names the read
      Fog::Hyperv.wrap_rows(handle_mock_response(_method: 'get_scvmm_vm_states'))
    end
  end
end
