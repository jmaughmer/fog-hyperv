# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # rubocop:disable Metrics/ParameterLists -- the wire contract names every parameter, and the changes splat mirrors the verb's
    # The edit verb: Set-SCVirtualMachine carries only the named changes in
    # ONE splat. The machine resolves first (the D3 rule — either GUID), and
    # the answer is the re-resolved, model-mapped row, so the caller merges a
    # row SCVMM itself vouches for.
    # @return [Hash] the mapped VM row after the edit
    def set_scvmm_vm(id:, name: nil, description: nil, memory: nil, cpu_count: nil,
                     notes: nil, secure_boot_template: nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      changes = scvmm_vm_changes(
        name: name, description: description, memory: memory, cpu_count: cpu_count,
        notes: notes, secure_boot_template: secure_boot_template
      )
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id)}
        $fogVM | Set-SCVirtualMachine -VMMServer $script:FogVmmServer#{" #{changes.join(' ')}" unless changes.empty?}
        #{scvmm.vm_lookup_snippet(id: id)}
        $fogOut = [PSCustomObject]@{ vm = $fogVM | Select-Object #{scvmm::SCVMM_VM_FIELDS} }
        Fog-ScvmmJson $fogOut
      PS
      scvmm.vm_row(run_scvmm_script(body)[:vm])
    end

    private

    # Only the named changes ride the splat — an unnamed parameter is not a
    # nil write, it is an absent one.
    def scvmm_vm_changes(name:, description:, memory:, cpu_count:, notes:, secure_boot_template:)
      scvmm = Fog::Hyperv::Utils::Scvmm
      changes = []
      changes << "-Name #{Fog::Hyperv::Utils::PsQuote.quote(name.to_s)}" if name
      changes << "-Description #{Fog::Hyperv::Utils::PsQuote.quote(description.to_s)}" if description
      changes << "-MemoryMB #{scvmm.whole_number(memory, 'memory')}" if memory
      changes << "-CPUCount #{scvmm.whole_number(cpu_count, 'cpu_count')}" if cpu_count
      changes << "-Notes #{Fog::Hyperv::Utils::PsQuote.quote(notes.to_s)}" if notes
      changes << "-SecureBootTemplate #{Fog::Hyperv::Utils::PsQuote.quote(secure_boot_template.to_s)}" if secure_boot_template
      changes
    end
    # rubocop:enable Metrics/ParameterLists
  end

  class Mock
    # The fixture answers the same mapped-row shape — the edit path reads it
    # with no machine behind the client.
    def set_scvmm_vm(**_args)
      reply = handle_mock_response(_method: 'set_scvmm_vm')
      Fog::Hyperv::Utils::Scvmm.vm_row(reply[:vm])
    end
  end
end
