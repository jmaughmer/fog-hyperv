# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The centralized VM listing — ONE shell, no per-node fan-out — and the
    # D3 single-VM lookup: a named id matches EITHER the Hyper-V VMId or the
    # SCVMM ID client-side (Get-SCVirtualMachine has no -VMId parameter), and
    # a miss raises Fog::Errors::NotFound through the sentinel. Every answer
    # row is model-mapped at the seam (utils/scvmm.rb): VMId IS id, the SCVMM
    # ID rides as scvmm_id. The name: filter rides the cmdlet's own -Name
    # set; the scvmm_id: hint rides the indexed -ID fast path.
    # @param id [String,nil] the VMId or SCVMM ID to resolve; nil lists all
    # @param name [String,nil] the machine name to resolve through -Name
    # @param scvmm_id [String,nil] the cached SCVMM ID hint for the fast path
    # @return [Hash,Array<Hash>] the mapped row, or every mapped row
    def get_scvmm_vm(id: nil, name: nil, scvmm_id: nil)
      lookup = !id.nil? || !name.to_s.strip.empty? || !scvmm_id.to_s.strip.empty?
      body = scvmm_vm_show_body(id: id, name: name, scvmm_id: scvmm_id)
      reply = run_scvmm_script(body, retryable: true)
      return Fog::Hyperv::Utils::Scvmm.vm_row(reply[:vm]) if lookup

      Fog::Hyperv.wrap_rows(reply[:vms]).map { |row| Fog::Hyperv::Utils::Scvmm.vm_row(row) }
    end

    private

    def scvmm_vm_show_body(id:, name:, scvmm_id:)
      lookup =
        if id || !scvmm_id.to_s.strip.empty?
          Fog::Hyperv::Utils::Scvmm.require_vm_snippet(id: id, scvmm_id: scvmm_id)
        elsif name && !name.to_s.strip.empty?
          scvmm_vm_name_lookup_body(name)
        end
      return scvmm_vm_listing_body unless lookup

      <<~PS
        #{lookup}
        $fogOut = [PSCustomObject]@{ vm = $fogVM | Select-Object #{Fog::Hyperv::Utils::Scvmm::SCVMM_VM_FIELDS} }
        Fog-ScvmmJson $fogOut
      PS
    end

    # The native name filter: the cmdlet's own -Name set, no client-side scan.
    def scvmm_vm_name_lookup_body(name)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(name.to_s)
      <<~PS
        $fogVM = Get-SCVirtualMachine -VMMServer $script:FogVmmServer -Name #{quoted} |
          Select-Object -First 1
        if ($null -eq $fogVM) {
          #{Fog::Hyperv::Utils::Scvmm.not_found_sentinel('virtual machine', name)}
          return
        }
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
    # raises NotFound; the listing answers every mapped row with no machine
    # behind the client. The scvmm_id hint rides the indexed lookup first — a
    # miss falls to the D3 match, the wire's verified fallback.
    def get_scvmm_vm(id: nil, name: nil, scvmm_id: nil)
      rows = handle_mock_response(_method: 'get_scvmm_vm').map do |row|
        Fog::Hyperv::Utils::Scvmm.vm_row(row)
      end
      return rows if id.to_s.strip.empty? && name.to_s.strip.empty? && scvmm_id.to_s.strip.empty?

      wanted = id.to_s
      named = name.to_s
      hint = scvmm_id.to_s
      hit = rows.find do |row|
        next true if !hint.empty? && row[:scvmm_id].to_s.casecmp(hint).zero?
        next false unless hint.empty?

        if wanted.empty?
          row[:name].to_s.casecmp(named).zero?
        else
          row[:id].to_s.casecmp(wanted).zero? || row[:scvmm_id].to_s.casecmp(wanted).zero?
        end
      end
      raise Fog::Errors::NotFound, "no virtual machine matches #{wanted.empty? ? named : wanted}" unless hit

      hit
    end
  end
end
