# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Lists every machine in one shell, or reads one by name or by either id. A machine that
    # does not exist raises Fog::Errors::NotFound.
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
    # Like the real read: either GUID finds the machine, the scvmm_id hint is tried first, and a
    # miss raises NotFound.
    def get_scvmm_vm(id: nil, name: nil, scvmm_id: nil)
      rows = handle_mock_response(_method: 'get_scvmm_vm').map do |row|
        Fog::Hyperv::Utils::Scvmm.vm_row(row)
      end
      return rows if id.to_s.strip.empty? && name.to_s.strip.empty? && scvmm_id.to_s.strip.empty?

      wanted = id.to_s.strip
      named = name.to_s.strip
      hint = scvmm_id.to_s.strip
      hit = rows.find { |row| row[:scvmm_id].to_s.casecmp(hint).zero? } unless hint.empty?
      hit ||= if !wanted.empty?
                rows.find { |row| row[:id].to_s.casecmp(wanted).zero? || row[:scvmm_id].to_s.casecmp(wanted).zero? }
              elsif !named.empty?
                rows.find { |row| row[:name].to_s.casecmp(named).zero? }
              end
      label = [wanted, named, hint].find { |value| !value.empty? }
      raise Fog::Errors::NotFound, "no virtual machine matches #{label}" unless hit

      hit
    end
  end
end
