# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # rubocop:disable Metrics/ParameterLists -- the wire contract names every parameter, and the changes splat mirrors the verb's
    # The edit verb: Set-SCVirtualMachine carries only the named changes in
    # ONE splat. The machine resolves first (the D3 rule — either GUID), and
    # the answer is the re-resolved, model-mapped row, so the caller merges a
    # row SCVMM itself vouches for. The VM-off settings (dynamic memory, HA,
    # preferred owners) refuse while the machine is not Off — never auto-stop.
    # @return [Hash] the mapped VM row after the edit
    def set_scvmm_vm(id:, name: nil, description: nil, memory: nil, cpu_count: nil,
                     cloud: nil, secure_boot_template: nil, secure_boot_enabled: nil,
                     dynamic_memory_enabled: nil, memory_minimum: nil, memory_maximum: nil,
                     highly_available: nil, preferred_owners: nil, tpm_enabled: nil, scvmm_id: nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      scvmm.scvmm_refuse_tpm!(tpm_enabled)
      owners = Array(preferred_owners).map { |owner| owner.to_s.strip }.reject(&:empty?)
      changes = scvmm_vm_changes(
        name: name, description: description, memory: memory, cpu_count: cpu_count,
        cloud: cloud, secure_boot_template: secure_boot_template, secure_boot_enabled: secure_boot_enabled,
        dynamic_memory_enabled: dynamic_memory_enabled, memory_minimum: memory_minimum,
        memory_maximum: memory_maximum, highly_available: highly_available, preferred_owners: owners
      )
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id, scvmm_id: scvmm_id)}
        #{scvmm.scvmm_cloud_resolution(cloud)}
        #{scvmm.scvmm_owner_resolution(owners)}
        #{scvmm_vm_off_guard(changes)}
        #{scvmm_vm_write(changes, id: id, scvmm_id: scvmm_id)}
        $fogOut = [PSCustomObject]@{ vm = $fogVM | Select-Object #{scvmm::SCVMM_VM_FIELDS} }
        Fog-ScvmmJson $fogOut
      PS
      scvmm.vm_row(run_scvmm_script(body)[:vm])
    end

    private

    # The VM-off settings refuse while the machine is not Off — a stop to
    # satisfy the edit is a power event the caller did not ask for. The
    # status rides its string form, the remove verb's idiom.
    def scvmm_vm_off_guard(changes)
      return '' unless changes.any? { |change| change.match?(/DynamicMemory|HighlyAvailable|ClusterPreferredOwner/) }

      <<~PS
        if ("$($fogVM.Status)" -notmatch 'Off|Stopped') {
          Fog-ScvmmSentinel '#{Fog::Hyperv::Utils::Scvmm::REFUSED}' 'dynamic memory, HA, and preferred-owner settings require the machine Off'
          return
        }
      PS
    end

    # The write leg: no changes, no write — the resolved row IS the
    # answer. A write captures the object the cmdlet returns instead of paying
    # a second full scan; the scan is the fallback for a cmdlet that answers
    # nothing.
    def scvmm_vm_write(changes, id:, scvmm_id:)
      return '' if changes.empty?

      <<~PS
        $fogSet = Set-SCVirtualMachine -VM $fogVM #{changes.join(' ')}
        if ($null -eq $fogSet) {
          #{Fog::Hyperv::Utils::Scvmm.vm_lookup_snippet(id: id, scvmm_id: scvmm_id).strip}
        }
        else {
          $fogVM = $fogSet
        }
      PS
    end

    # Only the named changes ride the splat — an unnamed parameter is not a
    # nil write, it is an absent one. An EMPTY description is a named change
    # (the clear); the notes parameter itself does not exist on this
    # cmdlet's surface (B4.4(c), measured), so Foreman's notes ride
    # description. The cloud rides its resolved typed object; the owners ride
    # their resolved ordered array.
    def scvmm_vm_changes(name:, description:, memory:, cpu_count:, cloud:,
                         secure_boot_template:, secure_boot_enabled:,
                         dynamic_memory_enabled:, memory_minimum:, memory_maximum:,
                         highly_available:, preferred_owners:)
      scvmm = Fog::Hyperv::Utils::Scvmm
      changes = []
      changes << "-Name #{Fog::Hyperv::Utils::PsQuote.quote(name.to_s)}" if name
      changes << "-Description #{Fog::Hyperv::Utils::PsQuote.quote(description.to_s)}" unless description.nil?
      changes << "-MemoryMB #{scvmm.whole_number(memory, 'memory')}" if memory
      changes << "-CPUCount #{scvmm.whole_number(cpu_count, 'cpu_count')}" if cpu_count
      changes << '-Cloud $fogCloud' unless cloud.to_s.strip.empty?
      changes << "-SecureBootTemplate #{Fog::Hyperv::Utils::PsQuote.quote(secure_boot_template.to_s)}" if secure_boot_template
      unless secure_boot_enabled.nil?
        enabled = scvmm.strict_bool(secure_boot_enabled, 'secure_boot_enabled')
        changes << (enabled ? '-SecureBootEnabled $true' : '-SecureBootEnabled $false')
      end
      unless dynamic_memory_enabled.nil?
        enabled = scvmm.strict_bool(dynamic_memory_enabled, 'dynamic_memory_enabled')
        changes << (enabled ? '-DynamicMemoryEnabled $true' : '-DynamicMemoryEnabled $false')
      end
      changes << "-DynamicMemoryMinimumMB #{scvmm.whole_number(memory_minimum, 'memory_minimum')}" if memory_minimum
      changes << "-DynamicMemoryMaximumMB #{scvmm.whole_number(memory_maximum, 'memory_maximum')}" if memory_maximum
      unless highly_available.nil?
        enabled = scvmm.strict_bool(highly_available, 'highly_available')
        changes << (enabled ? '-HighlyAvailable $true' : '-HighlyAvailable $false')
      end
      changes << '-ClusterPreferredOwner $fogOwners' unless preferred_owners.empty?
      changes
    end
    # rubocop:enable Metrics/ParameterLists
  end

  class Mock
    # The fixture answers the same mapped-row shape — the edit path reads it
    # with no machine behind the client.
    def set_scvmm_vm(**args)
      requires args, :id

      reply = handle_mock_response(_method: 'set_scvmm_vm')
      Fog::Hyperv::Utils::Scvmm.vm_row(reply[:vm])
    end
  end
end
