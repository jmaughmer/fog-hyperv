# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The centralized VM listing — ONE shell, no per-node fan-out — and the
    # D3 single-VM lookup: a named id matches EITHER the Hyper-V VMId or the
    # SCVMM ID client-side (Get-SCVirtualMachine has no -VMId parameter), and
    # a miss raises Fog::Errors::NotFound through the sentinel. Every answer
    # row is model-mapped at the seam (utils/scvmm.rb): VMId IS id, the SCVMM
    # ID rides as scvmm_id.
    # @param id [String,nil] the VMId or SCVMM ID to resolve; nil lists all
    # @return [Hash,Array<Hash>] the mapped row, or every mapped row
    def get_scvmm_vm(id: nil)
      body = id ? scvmm_vm_lookup_body(id) : scvmm_vm_listing_body
      reply = run_scvmm_script(body, retryable: true)
      return Fog::Hyperv::Utils::Scvmm.vm_row(reply[:vm]) if id

      Fog::Hyperv.wrap_rows(reply[:vms]).map { |row| Fog::Hyperv::Utils::Scvmm.vm_row(row) }
    end

    private

    def scvmm_vm_lookup_body(id)
      <<~PS
        #{Fog::Hyperv::Utils::Scvmm.require_vm_snippet(id: id)}
        $fogOut = [PSCustomObject]@{ vm = $fogVM | Select-Object #{Fog::Hyperv::Utils::Scvmm::SCVMM_VM_FIELDS} }
        Fog-ScvmmJson $fogOut
      PS
    end

    def scvmm_vm_listing_body
      <<~PS
        $fogOut = [PSCustomObject]@{
          vms = @(Get-SCVirtualMachine -VMMServer $script:FogVmmServer |
            Select-Object #{Fog::Hyperv::Utils::Scvmm::SCVMM_VM_FIELDS})
        }
        Fog-ScvmmJson $fogOut
      PS
    end
  end

  class Mock
    # The D3 rule the fixture answers too: a named id resolves by EITHER
    # GUID — the stored machine's null VMId resolves through ID only — a miss
    # raises NotFound, and the listing answers every mapped row, with no
    # machine behind the client.
    def get_scvmm_vm(id: nil)
      rows = handle_mock_response(_method: 'get_scvmm_vm').map do |row|
        Fog::Hyperv::Utils::Scvmm.vm_row(row)
      end
      return rows if id.to_s.strip.empty?

      wanted = id.to_s
      hit = rows.find do |row|
        row[:id].to_s.casecmp(wanted).zero? || row[:scvmm_id].to_s.casecmp(wanted).zero?
      end
      raise Fog::Errors::NotFound, "no virtual machine matches #{wanted}" unless hit

      hit
    end
  end
end
