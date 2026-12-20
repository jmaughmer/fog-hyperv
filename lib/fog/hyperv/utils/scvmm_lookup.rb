# frozen_string_literal: true

require 'fog/hyperv/utils/ps_quote'

# Finds the machine and every object that a script needs, or answers the miss.
module Fog::Hyperv::Utils::Scvmm
  class << self
    # The identity lookup: Get-SCVirtualMachine has no -VMId parameter, so
    # the match is client-side — EITHER the Hyper-V VMId or the SCVMM ID
    # resolves, which is how a direct-mode bootdisk vm_id and an in-flight
    # scvmm_id both find their machine.
    def vm_lookup_snippet(id:, scvmm_id: nil)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(id.to_s)
      hint = scvmm_id.to_s
      return vm_lookup_scan(quoted) unless Fog::Hyperv::Utils::ClusterCapacity::GUID_SHAPE.match?(hint)

      quoted_hint = Fog::Hyperv::Utils::PsQuote.quote(hint)
      if id.to_s.strip.empty?
        # The hint IS the ref: the indexed lookup answers it (a miss answers
        # in 0.06 s — the fallback exists for a stale hint, not a slow miss).
        <<~PS
          $fogVM = try { Get-SCVirtualMachine -VMMServer $script:FogVmmServer -ID #{quoted_hint} -ErrorAction Stop } catch { $null }
        PS
      else
        # The indexed -ID lookup first, VERIFIED under both GUIDs — a stale
        # hint falls back to the full scan, never binds the wrong machine.
        <<~PS
          $fogVM = try { Get-SCVirtualMachine -VMMServer $script:FogVmmServer -ID #{quoted_hint} -ErrorAction Stop } catch { $null }
          if ($null -eq $fogVM -or ([string]$fogVM.VMId -ne #{quoted} -and [string]$fogVM.ID -ne #{quoted})) {
            $fogVM = Get-SCVirtualMachine -VMMServer $script:FogVmmServer |
              Where-Object { $_.VMId -eq #{quoted} -or $_.ID -eq #{quoted} } |
              Select-Object -First 1
          }
        PS
      end
    end

    def vm_lookup_scan(quoted)
      <<~PS
        $fogVM = Get-SCVirtualMachine -VMMServer $script:FogVmmServer |
          Where-Object { $_.VMId -eq #{quoted} -or $_.ID -eq #{quoted} } |
          Select-Object -First 1
      PS
    end

    # The miss sentinel as ONE single-quoted literal: composed in Ruby, PsQuote-quoted
    # whole — a hostile id/name never rides a subexpression (a double-quoted message would).
    def not_found_sentinel(label, ref)
      "Fog-ScvmmSentinel '#{NOT_FOUND}' #{Fog::Hyperv::Utils::PsQuote.quote("no #{label} matches #{ref}")}"
    end

    # The shared resolve-and-refuse block every lookup rides: ONE cmdlet, ONE
    # variable, ONE ref. The match fragment interpolates only the PsQuote-quoted
    # ref (single-quoted — never interpolated), the sentinel rides
    # not_found_sentinel's whole-string quoting.
    def require_object_snippet(cmdlet:, var:, ref:, label:, matches: nil)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(ref.to_s)
      matches ||= "$_.Id -eq #{quoted}"
      <<~PS
        $#{var} = #{cmdlet} |
          Where-Object { #{matches} } |
          Select-Object -First 1
        if ($null -eq $#{var}) {
          #{not_found_sentinel(label, ref)}
          return
        }
      PS
    end

    # The lookup PLUS the miss sentinel: every VM-targeted body resolves the
    # machine first, and a miss answers FOG_SCVMM_NOT_FOUND — the sentinel
    # protocol turns it into Fog::Errors::NotFound, never a nil-dereference
    # deeper in the script.
    def require_vm_snippet(id:, scvmm_id: nil, label: 'virtual machine')
      ref = id.to_s.strip.empty? ? scvmm_id : id
      <<~PS
        #{vm_lookup_snippet(id: id, scvmm_id: scvmm_id)}
        if ($null -eq $fogVM) {
          #{not_found_sentinel(label, ref)}
          return
        }
      PS
    end

    # The adapter resolved INSIDE the already-resolved VM, with the same miss
    # sentinel: the child's identity never dangles into a nil-dereference.
    def require_adapter_snippet(id:, label: 'virtual network adapter')
      require_object_snippet(cmdlet: 'Get-SCVirtualNetworkAdapter -VM $fogVM -VMMServer $script:FogVmmServer',
                             var: 'fogNic', ref: id, label: label)
    end

    # Get-SCIPAddress takes -IPAddress or -GrantToObjectID, never both. Finds
    # nothing when the address is already released.
    def ip_allocation_snippet(nic:, var:, address:)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(address.to_s)
      <<~PS
        $#{var} = Get-SCIPAddress -VMMServer $script:FogVmmServer -GrantToObjectID #{nic}.Id -Assigned |
          Where-Object { @("$($_.Address)", "$($_.IPAddress)", "$($_.Name)") -contains #{quoted} } |
          Select-Object -First 1
      PS
    end

    def ip_revocation(var)
      "Revoke-SCIPAddress -VMMServer $script:FogVmmServer -AllocatedIPAddress $#{var} -ReturnToPool $true -Force"
    end

    # The typed-object resolutions the disk and create verbs compose ahead of
    # their call: every typed reference binds as a live OBJECT, a quoted name
    # binds nowhere.
    def scvmm_storage_classification_resolution(ref)
      return '' if ref.to_s.strip.empty?

      require_object_snippet(cmdlet: 'Get-SCStorageClassification -VMMServer $script:FogVmmServer',
                             var: 'fogStorageClass', ref: ref, label: 'storage classification',
                             matches: ref_matches(ref))
    end

    def scvmm_hardware_profile_resolution(ref)
      return '' if ref.to_s.strip.empty?

      require_object_snippet(cmdlet: 'Get-SCHardwareProfile -VMMServer $script:FogVmmServer',
                             var: 'fogHwProfile', ref: ref, label: 'hardware profile',
                             matches: ref_matches(ref))
    end

    def scvmm_cloud_resolution(ref)
      return '' if ref.to_s.strip.empty?

      require_object_snippet(cmdlet: 'Get-SCCloud -VMMServer $script:FogVmmServer',
                             var: 'fogCloud', ref: ref, label: 'cloud', matches: ref_matches(ref))
    end

    # The preferred owners resolve to live VMHost objects IN ORDER — the
    # failover priority is the caller's array order verbatim, never a sort.
    # A miss names the owner and emits the sentinel before any write composes.
    def scvmm_owner_resolution(preferred_owners)
      return '' if preferred_owners.empty?

      lines = ['$fogOwners = @()', '$fogHostRows = @(Get-SCVMHost -VMMServer $script:FogVmmServer)']
      preferred_owners.each do |owner|
        quoted = Fog::Hyperv::Utils::PsQuote.quote(owner.to_s)
        lines << <<~PS
          $fogOwner = $fogHostRows |
            Where-Object { $_.Name -eq #{quoted} -or $_.ComputerName -eq #{quoted} -or $_.FQDN -eq #{quoted} } | Select-Object -First 1
          if ($null -eq $fogOwner) {
            #{not_found_sentinel('virtual machine host', owner)}
            return
          }
          $fogOwners += $fogOwner
        PS
      end
      lines.join("\n")
    end

    def ref_matches(ref)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(ref.to_s)
      "$_.Id -eq #{quoted} -or $_.Name -eq #{quoted}"
    end

    # One resolution block per ref that is present (the template-resolution
    # pattern + the miss sentinel), composed ahead of the verb.
    def nic_object_resolutions(refs, seen: nil)
      refs.filter_map do |key, ref|
        spec = NIC_OBJECT_REFS[key]
        next if spec.nil? || ref.to_s.strip.empty?

        cmdlet, var, label = spec
        # Each distinct ref is looked up once and keeps its own variable.
        if seen
          pair = [cmdlet, ref.to_s]
          next if seen.key?(pair)

          taken = seen.keys.count { |seen_cmdlet, _ref| seen_cmdlet == cmdlet }
          var = "#{var}#{taken + 1}" if taken.positive?
          seen[pair] = var
        end
        quoted = Fog::Hyperv::Utils::PsQuote.quote(ref.to_s)
        require_object_snippet(cmdlet: "#{cmdlet} -VMMServer $script:FogVmmServer",
                               var: var, ref: ref, label: label,
                               matches: "$_.Id -eq #{quoted} -or $_.Name -eq #{quoted}")
      end.join("\n")
    end

    # The variable a create's earlier lookup stored this ref in.
    def nic_object_var(key, ref, seen)
      "$#{seen.fetch([NIC_OBJECT_REFS.fetch(key).first, ref.to_s])}"
    end

    # The NIC wire list — the probe's VM-set surface — as ONE list of PS
    # fragments both NIC verbs compose from (shared parameters cannot drift).
    # Fabric refs ride resolution VARIABLES; MAC/VLAN ride as literals.
    def nic_param_parts(vm_network: nil, vm_subnet: nil, logical_switch: nil, # rubocop:disable Metrics/ParameterLists
                        logical_network: nil, port_classification: nil, vlans_enabled: nil, vlan_id: nil,
                        mac_address: nil, mac_address_type: nil)
      parts = []
      parts << '-VMNetwork $fogNicNetwork' unless vm_network.to_s.strip.empty?
      parts << '-VMSubnet $fogNicSubnet' unless vm_subnet.to_s.strip.empty?
      parts << '-LogicalSwitch $fogNicSwitch' unless logical_switch.to_s.strip.empty?
      parts << '-LogicalNetwork $fogNicLnd' unless logical_network.to_s.strip.empty?
      parts << '-PortClassification $fogNicPort' unless port_classification.to_s.strip.empty?
      unless vlans_enabled.nil?
        flag = strict_bool(vlans_enabled, 'vlans_enabled')
        parts << (flag ? '-VLanEnabled $true' : '-VLanEnabled $false')
      end
      parts << "-VLanID #{whole_number(vlan_id, 'vlan_id')}" unless vlan_id.nil?
      parts << "-MACAddress #{Fog::Hyperv::Utils::PsQuote.quote(mac_address.to_s)}" if mac_address
      parts << "-MACAddressType #{Fog::Hyperv::Utils::PsQuote.quote(mac_address_type.to_s)}" if mac_address_type
      parts
    end
  end
end
