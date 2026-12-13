# frozen_string_literal: true

require 'fog/hyperv/utils/ps_quote'

# The one-script post-create finisher's composition fragments: the
# pre-write resolutions, the step runner, the ten fixed idempotent steps, and
# the answer. Every mutable value the steps share rides the runner's
# hashtable — a plain variable assigned inside a step's script block never
# leaves the block's own scope, a hashtable member does (the measured rule).
# hygiene: size-exempt — the ten finisher steps are one cohesive machine: the
# runner, the steps, and the answer are one contract, and splitting them would
# scatter the ledger a reader follows step by step.
module Fog::Hyperv::Utils::ScvmmFinish
  # rubocop:disable-next Metrics/ClassLength -- the size-exempt decision above: one step ledger, one runner
  class << self
    # All references resolve BEFORE step 1 mutates anything (the contract's
    # zero-changes promise): the machine (D3 + the cached-ID hint), its adapters, the
    # cloud, the default MAC pool, every row's pools, the owners, the taken set.
    def scvmm_finish_resolutions(intent)
      scvmm = Fog::Hyperv::Utils::Scvmm
      existing = intent[:existing_adapter_ids].map { |id| Fog::Hyperv::Utils::PsQuote.quote(id.to_s) }
      [
        scvmm.require_vm_snippet(id: intent[:id], scvmm_id: intent[:scvmm_id]),
        '$fogAdapters = @(Get-SCVirtualNetworkAdapter -VM $fogVM -VMMServer $script:FogVmmServer)',
        "$fogExistingIds = @#{existing.empty? ? '()' : "(#{existing.join(', ')})"}",
        scvmm.scvmm_cloud_resolution(intent[:cloud]),
        scvmm_finish_default_pool(intent),
        scvmm_finish_row_pools(intent),
        scvmm.scvmm_owner_resolution(intent[:preferred_owners]),
        scvmm_finish_taken_seed(intent)
      ].reject { |part| part.to_s.strip.empty? }.join("\n")
    end

    # The default MAC pool: the named ref, or — host-group-only — the first
    # pool whose live-verified HostGroups join (the D6 property) lists it. Its
    # grant rows seed the taken set, the step-3 idempotency source.
    def scvmm_finish_default_pool(intent)
      pool_ref = intent[:default_mac_pool].to_s.strip
      group_ref = intent[:host_group].to_s.strip
      return '' if pool_ref.empty? && group_ref.empty?

      lines = ['$fogDefaultMacPool = $null']
      if pool_ref.empty?
        quoted = Fog::Hyperv::Utils::PsQuote.quote(group_ref)
        lines << <<~PS
          $fogDefaultMacPool = Get-SCMACAddressPool -VMMServer $script:FogVmmServer |
            Where-Object {
              @($_.HostGroups | Where-Object { $null -ne $_ -and ($_.Id -eq #{quoted} -or $_.Name -eq #{quoted}) }).Count -gt 0
            } | Select-Object -First 1
          if ($null -eq $fogDefaultMacPool) {
            #{Fog::Hyperv::Utils::Scvmm.not_found_sentinel('MAC address pool serving host group', group_ref)}
            return
          }
        PS
      else
        quoted = Fog::Hyperv::Utils::PsQuote.quote(pool_ref)
        lines << <<~PS
          $fogDefaultMacPool = Get-SCMACAddressPool -VMMServer $script:FogVmmServer |
            Where-Object { $_.Name -eq #{quoted} -or $_.Id -eq #{quoted} } | Select-Object -First 1
          if ($null -eq $fogDefaultMacPool) {
            #{Fog::Hyperv::Utils::Scvmm.not_found_sentinel('MAC address pool', pool_ref)}
            return
          }
        PS
      end
      lines << Fog::Hyperv::Utils::ScvmmMac.scvmm_mac_grant_seed_lines('$fogDefaultMacPool')
      lines.join("\n")
    end

    # Every row's MAC and IP pools, deduped AT COMPOSITION TIME per
    # (cmdlet, ref) — two rows sharing a pool resolve once, and a ref naming
    # both a MAC and an IP pool keeps its two distinct objects (the cache
    # key carries the cmdlet). Each miss names the pool before any mutation.
    def scvmm_finish_row_pools(intent)
      lines = ['$fogRowPools = @{}', '$fogPoolCache = @{}']
      seen = {}
      intent[:network_adapters].each_with_index do |nic, position|
        { mac: nic[:mac_address_pool], v4: nic[:ipv4_address_pool], v6: nic[:ipv6_address_pool] }.each do |slot, ref|
          next if ref.to_s.strip.empty?

          quoted = Fog::Hyperv::Utils::PsQuote.quote(ref.to_s)
          cmdlet = slot == :mac ? 'Get-SCMACAddressPool' : 'Get-SCStaticIPAddressPool'
          label = slot == :mac ? 'MAC address pool' : 'IP address pool'
          cache_key = Fog::Hyperv::Utils::PsQuote.quote("#{cmdlet}:#{ref}")
          seen_key = [cmdlet, ref.to_s]
          unless seen[seen_key]
            seen[seen_key] = true
            lines << <<~PS
              $fogPoolHit = #{cmdlet} -VMMServer $script:FogVmmServer |
                Where-Object { $_.Name -eq #{quoted} -or $_.Id -eq #{quoted} } | Select-Object -First 1
              if ($null -eq $fogPoolHit) {
                #{Fog::Hyperv::Utils::Scvmm.not_found_sentinel(label, ref)}
                return
              }
              $fogPoolCache[#{cache_key}] = $fogPoolHit
            PS
          end
          lines << "$fogRowPools['#{position}.#{slot}'] = $fogPoolCache[#{cache_key}]"
        end
      end
      lines.join("\n")
    end

    # The taken-set seed for the step-4 picker: the avoid list, every explicit
    # row MAC, and — when a pool source is named — every live adapter on the
    # server (a pick must not collide with any address in use anywhere).
    def scvmm_finish_taken_seed(intent)
      seeds = (intent[:avoid_macs] + intent[:network_adapters].filter_map { |nic| nic[:mac_address] }).map do |mac|
        "$fogTaken[#{Fog::Hyperv::Utils::PsQuote.quote(mac.to_s.gsub(/[:-]/, ''))}] = $true"
      end
      server_seed = if intent[:default_mac_pool].to_s.strip.empty? && intent[:host_group].to_s.strip.empty?
                      ''
                    else
                      <<~PS
                        foreach ($m in @(Get-SCVirtualNetworkAdapter -VMMServer $script:FogVmmServer -All |
                          Where-Object { $_.MACAddress } | ForEach-Object { "$($_.MACAddress)" })) {
                          $h = $m -replace '[:-]', ''
                          if ($h -match '^[0-9a-fA-F]{12}$') { $fogTaken[$h] = $true }
                        }
                      PS
                    end
      <<~PS
        $fogTaken = @{}
        #{seeds.join("\n")}
        #{server_seed}
      PS
    end

    # The requested rows as PS objects — the steps read their expectations off
    # these. Multi-line hashtable literals keep every line inside the width.
    def scvmm_finish_rows(intent)
      return '$fogRows = @()' if intent[:network_adapters].empty?

      entries = intent[:network_adapters].each_with_index.map do |nic, position|
        body = <<~PS
          [PSCustomObject]@{
            mac_address = #{nic[:mac_address] ? Fog::Hyperv::Utils::PsQuote.quote(nic[:mac_address]) : '$null'}
            vlan_id = #{nic[:vlan_id].nil? ? '$null' : nic[:vlan_id]}
            mac_pool_key = #{nic[:mac_address_pool].to_s.strip.empty? ? '$null' : "'#{position}.mac'"}
            v4_pool_key = #{nic[:ipv4_address_pool].to_s.strip.empty? ? '$null' : "'#{position}.v4'"}
            v6_pool_key = #{nic[:ipv6_address_pool].to_s.strip.empty? ? '$null' : "'#{position}.v6'"}
            ip_address = #{nic[:ip_address] ? Fog::Hyperv::Utils::PsQuote.quote(nic[:ip_address].to_s) : '$null'}
            ip6_address = #{nic[:ip6_address] ? Fog::Hyperv::Utils::PsQuote.quote(nic[:ip6_address].to_s) : '$null'}
          }
        PS
        body.strip
      end
      <<~PS
        $fogRows = @(
        #{entries.join(",\n")}
        )
      PS
    end

    # The step runner (the plan's shape verbatim): needed false skips, a throw
    # records the step failed and halts the rest. The state members cross the
    # script-block scope boundary that plain variables never do.
    def scvmm_finish_runner
      <<~PS
        $fogState = @{ Failed = $false; Steps = New-Object System.Collections.ArrayList }
        function Fog-Step([string]$fogName, [string]$fogTarget, [scriptblock]$fogNeeded, [scriptblock]$fogDo) {
          if ($fogState.Failed) { return }
          $fogResult = 'skipped'; $fogText = $null
          try { if (& $fogNeeded) { $null = & $fogDo; $fogResult = 'done' } }
          catch { $fogResult = 'failed'; $fogText = "$($_.Exception.Message)"; $fogState.Failed = $true }
          $null = $fogState.Steps.Add([PSCustomObject]@{ name = $fogName; target = $fogTarget; result = $fogResult; message = $fogText })
        }
        $fogState.VM = $fogVM
        $fogState.Adapters = $fogAdapters
      PS
    end

    # Step 1 — pairing: rows to live adapters by normalized MAC (D6); rows
    # without a MAC pair with the unclaimed remainder by order (existing ids
    # filtered out — the D6 fallback). Any unmatched row fails the run; the
    # unpaired live adapters ride as Extras for step 4.
    def scvmm_finish_step_pair(intent)
      <<~PS
        Fog-Step 'pair_adapters' '#{intent[:network_adapters].size} requested adapter(s)' { $true } {
          $fogState.Pairs = @()
          $fogPairedIds = @{}
          foreach ($fogRow in $fogRows) {
            if (-not $fogRow.mac_address) { continue }
            $fogWantHex = ($fogRow.mac_address -replace '[:-]', '')
            $fogHits = @($fogAdapters | Where-Object {
              -not $fogPairedIds.ContainsKey([string]$_.Id) -and
              (("$($_.MACAddress)" -replace '[:-]', '') -eq $fogWantHex)
            })
            if ($fogHits.Count -eq 0) { throw "no live adapter carries the requested MAC $($fogRow.mac_address)" }
            $fogPairedIds[[string]$fogHits[0].Id] = $true
            # The paired mark rides Add-Member: a PSCustomObject literal
            # refuses a direct new-property assignment.
            $null = $fogRow | Add-Member -NotePropertyName 'paired' -NotePropertyValue $true
            $fogState.Pairs += [PSCustomObject]@{ row = $fogRow; adapter = $fogHits[0] }
          }
          $fogFallbackRows = @($fogRows | Where-Object { -not $_.paired })
          $fogRemain = @($fogAdapters | Where-Object {
            -not $fogPairedIds.ContainsKey([string]$_.Id) -and $fogExistingIds -notcontains [string]$_.Id
          })
          if ($fogFallbackRows.Count -ne $fogRemain.Count) {
            throw "the remaining requested adapters ($($fogFallbackRows.Count)) do not match the unclaimed live adapters ($($fogRemain.Count))"
          }
          for ($fogI = 0; $fogI -lt $fogFallbackRows.Count; $fogI++) {
            # The fallback pairing marks the adapter too — an unmarked pair
            # leaks into the step-4 extras, and the picker would re-set the
            # machine's settled MAC.
            $fogPairedIds[[string]$fogRemain[$fogI].Id] = $true
            $fogState.Pairs += [PSCustomObject]@{ row = $fogFallbackRows[$fogI]; adapter = $fogRemain[$fogI] }
          }
          $fogState.Extras = @($fogAdapters | Where-Object { -not $fogPairedIds.ContainsKey([string]$_.Id) })
        }
      PS
    end

    # Step 2 — static MACs: every paired adapter Static with its expected MAC
    # (a row without one carries the live address in canonical form). A write
    # rides only when the type or the address differs.
    def scvmm_finish_step_macs(intent)
      <<~PS
        Fog-Step 'set_static_macs' '#{intent[:network_adapters].size} adapter(s)' { $fogState.Pairs.Count -gt 0 } {
          foreach ($fogPair in $fogState.Pairs) {
            $fogNic = $fogPair.adapter
            $fogWant = $fogPair.row.mac_address
            $fogHaveHex = "$($fogNic.MACAddress)" -replace '[:-]', ''
            if (-not $fogWant) {
              $fogWant = ($fogHaveHex.ToLower() -replace '(.{2})', '$1:') -replace ':$', ''
            }
            if (-not $fogWant) { continue } # no expected MAC, no live address: nothing to make static
            $fogWantHex = $fogWant -replace '[:-]', ''
            if ("$($fogNic.MACAddressType)" -ne 'Static' -or $fogHaveHex -ne $fogWantHex) {
              $null = $fogNic | Set-SCVirtualNetworkAdapter -MACAddress $fogWant -MACAddressType Static
            }
          }
        }
      PS
    end

    # Step 3 — pool records: grant the paired adapter's static MAC, skipping
    # when the pool's grant rows already list the address (the retry's
    # idempotency). The plan's literal `-MACAddressPool -MACAddress` read binds
    # NO measured parameter set (the table carries neither on one set) — the
    # check rides the measured ByPool read with a client-side normalized match,
    # the grant-row shape read defensively (unmeasured).
    def scvmm_finish_step_grants(intent)
      count = intent[:network_adapters].count { |nic| !nic[:mac_address_pool].to_s.strip.empty? }
      <<~PS
        Fog-Step 'grant_pool_records' '#{count} pool grant(s)' { #{count} -gt 0 } {
          foreach ($fogPair in $fogState.Pairs) {
            $fogKey = $fogPair.row.mac_pool_key
            if (-not $fogKey) { continue }
            $fogPool = $fogRowPools[$fogKey]
            $fogHex = if ($fogPair.row.mac_address) { ($fogPair.row.mac_address -replace '[:-]', '') }
                      else { "$($fogPair.adapter.MACAddress)" -replace '[:-]', '' }
            if (-not $fogHex) { continue } # pool row with no address anywhere: nothing to grant
            $fogListed = @(Get-SCMACAddress -VMMServer $script:FogVmmServer -MACAddressPool $fogPool |
              Where-Object {
                $fogRowHex = $null
                foreach ($prop in @('Address', 'MACAddress')) {
                  if ($_.PSObject.Properties[$prop]) { $fogRowHex = ("$($_.$prop)" -replace '[:-]', ''); break }
                }
                $fogRowHex -eq $fogHex
              })
            if ($fogListed.Count -eq 0) {
              $fogGrantMac = if ($fogPair.row.mac_address) { $fogPair.row.mac_address }
                             else { "$($fogPair.adapter.MACAddress)" }
              $null = Grant-SCMACAddress -MACAddressPool $fogPool -VirtualNetworkAdapter $fogPair.adapter -MACAddress $fogGrantMac
            }
          }
        }
      PS
    end

    # Step 4 — pin the extras: any unpaired live adapter still Dynamic rides
    # the D6 picker (the default pool, the taken set, the deterministic walk).
    # No pool named while an extra needs pinning fails the step.
    def scvmm_finish_step_pin
      walk = Fog::Hyperv::Utils::ScvmmMac.scvmm_mac_walk_block(
        index: '$fogExtraIndex', seed: nil, on_failure: :throw, seed_expression: '$fogVM.Name', chosen: false
      )
      <<~PS
        Fog-Step 'pin_template_adapters' 'unpaired adapters' {
          @($fogState.Extras | Where-Object { "$($_.MACAddressType)" -ne 'Static' }).Count -gt 0
        } {
          if ($null -eq $fogDefaultMacPool) {
            throw 'a template adapter is still Dynamic but no MAC address pool was named to pin it'
          }
          $fogMacPool = $fogDefaultMacPool
          $fogExtraIndex = 0
          foreach ($fogExtra in @($fogState.Extras | Where-Object { "$($_.MACAddressType)" -ne 'Static' })) {
        #{walk}
            $null = $fogExtra | Set-SCVirtualNetworkAdapter -MACAddress $fogPickedMac -MACAddressType Static
            $null = Grant-SCMACAddress -MACAddressPool $fogMacPool -VirtualNetworkAdapter $fogExtra -MACAddress $fogPickedMac
            $fogExtraIndex++
          }
        }
      PS
    end

    # Step 5 — VLANs: the requested id only when it differs (the create-time
    # VLAN as fallback). VLanEnabled is Nullable[bool]: it
    # rides the value form, never the bare switch.
    def scvmm_finish_step_vlans(intent)
      count = intent[:network_adapters].count { |nic| !nic[:vlan_id].nil? }
      <<~PS
        Fog-Step 'set_vlans' '#{count} vlan(s)' { #{count} -gt 0 } {
          foreach ($fogPair in $fogState.Pairs) {
            $fogRow = $fogPair.row
            if ($null -eq $fogRow.vlan_id) { continue }
            $fogNic = $fogPair.adapter
            if ($fogRow.vlan_id -ne $fogNic.VLanID -or -not $fogNic.VLanEnabled) {
              $null = $fogNic | Set-SCVirtualNetworkAdapter -VLanEnabled $true -VLanID $fogRow.vlan_id
            }
          }
        }
      PS
    end

    # Step 6 — IP grants, IPv4 then IPv6: a named address grants only when the
    # family does not hold it; a blank address auto-allocates only when the
    # family holds NOTHING (the double-allocation guard — a retry never
    # allocates twice). The held-address comparison reads defensively (the
    # element shape is unmeasured — the lab holds no IP pools).
    def scvmm_finish_step_ips(intent)
      count = intent[:network_adapters].count do |nic|
        !nic[:ipv4_address_pool].to_s.strip.empty? || !nic[:ipv6_address_pool].to_s.strip.empty?
      end
      <<~PS
        Fog-Step 'grant_ip_addresses' '#{count} ip grant(s)' { #{count} -gt 0 } {
          foreach ($fogPair in $fogState.Pairs) {
            $fogRow = $fogPair.row
            $fogNic = $fogPair.adapter
            foreach ($fogSpec in @(
              @{ key = $fogRow.v4_pool_key; have = @($fogNic.IPv4Addresses); want = $fogRow.ip_address },
              @{ key = $fogRow.v6_pool_key; have = @($fogNic.IPv6Addresses); want = $fogRow.ip6_address }
            )) {
              if (-not $fogSpec.key) { continue }
              $fogPool = $fogRowPools[$fogSpec.key]
              $fogWant = if ($fogSpec.want) { "$($fogSpec.want)" } else { $null }
              if ($fogWant) {
                $fogHeld = @($fogSpec.have | Where-Object {
                  $fogAddr = $null
                  foreach ($prop in @('IPAddress', 'Address')) {
                    if ($_.PSObject.Properties[$prop]) { $fogAddr = "$($_.$prop)"; break }
                  }
                  if ($null -eq $fogAddr) { $fogAddr = "$_" }
                  $fogAddr -eq $fogWant
                }).Count -gt 0
                if ($fogHeld) { continue }
                $null = Grant-SCIPAddress -VMMServer $script:FogVmmServer -StaticIPAddressPool $fogPool \
                  -GrantToObjectType VirtualNetworkAdapter -GrantToObjectID $fogNic.Id -IPAddress $fogWant
              } else {
                if ($fogSpec.have.Count -gt 0) { continue }
                $null = Grant-SCIPAddress -VMMServer $script:FogVmmServer -StaticIPAddressPool $fogPool \
                  -GrantToObjectType VirtualNetworkAdapter -GrantToObjectID $fogNic.Id
              }
            }
          }
        }
      PS
    end

    # Step 7 — the cloud assignment: only when named AND differing — the
    # create's rating scope never lands on the machine by itself.
    def scvmm_finish_step_cloud(intent)
      named = !intent[:cloud].to_s.strip.empty?
      needed = named ? '$null -ne $fogCloud -and [string]$fogVM.CloudId -ne [string]$fogCloud.Id' : '$false'
      <<~PS
        Fog-Step 'assign_cloud' 'cloud' { #{needed} } {
          $null = Set-SCVirtualMachine -VM $fogVM -Cloud $fogCloud
        }
      PS
    end

    # Step 8 — the post-create settings, each only when it differs; the
    # differing set splats ONE Set- call. The VM-off guard refuses the write
    # while the machine is not Off — never auto-stop (the edit verb's contract,
    # here a step failure instead of a sentinel).
    def scvmm_finish_step_settings(intent)
      dyn = intent[:dynamic_memory_enabled]
      min = intent[:memory_minimum]
      max = intent[:memory_maximum]
      ha = intent[:highly_available]
      owners = intent[:preferred_owners]
      named = !dyn.nil? || !min.nil? || !max.nil? || !ha.nil? || !owners.empty?
      <<~PS
        Fog-Step 'post_create_settings' 'dynamic memory, HA, preferred owners' { #{named ? '$true' : '$false'} } {
          $fogSplat = @{}
        #{scvmm_finish_setting_diff('DynamicMemoryEnabled', 'DynamicMemoryEnabled', dyn, bool: true)}
        #{scvmm_finish_setting_diff('DynamicMemoryMinimumMB', 'DynamicMemoryMinimumMB', min)}
        #{scvmm_finish_setting_diff('DynamicMemoryMaximumMB', 'DynamicMemoryMaximumMB', max)}
        #{scvmm_finish_setting_diff('HighlyAvailable', 'IsHighlyAvailable', ha, bool: true)}
        #{scvmm_finish_owner_diff(owners)}
          if ($fogSplat.Count -gt 0) {
            if ("$($fogVM.Status)" -notmatch 'Off|Stopped') {
              throw 'dynamic memory, HA, and preferred-owner settings require the machine Off'
            }
            $null = Set-SCVirtualMachine -VM $fogVM @fogSplat
          }
        }
      PS
    end

    # Step 9 — the re-read and verification: the machine re-answers by its ID
    # (the ID set, measured), the adapters re-read whole; every paired adapter
    # must be Static with its expected MAC, no adapter may stay Dynamic, and a
    # requested cloud must have landed. The answer rides these re-read rows.
    def scvmm_finish_step_verify
      <<~PS
        Fog-Step 'verify_machine' 'machine and adapters' { $true } {
          $fogVMRead = Get-SCVirtualMachine -VMMServer $script:FogVmmServer -ID $fogVM.ID | Select-Object -First 1
          if ($null -eq $fogVMRead) { throw 'the machine vanished before verification' }
          $fogState.VM = $fogVMRead
          $fogState.Adapters = @(Get-SCVirtualNetworkAdapter -VM $fogVMRead -VMMServer $script:FogVmmServer)
          foreach ($fogPair in $fogState.Pairs) {
            $fogNic = @($fogState.Adapters |
              Where-Object { [string]$_.Id -eq [string]$fogPair.adapter.Id }) | Select-Object -First 1
            if ($null -eq $fogNic) { throw "adapter $($fogPair.adapter.Name) vanished before verification" }
            $fogNicHex = "$($fogNic.MACAddress)" -replace '[:-]', ''
            if (-not $fogNicHex -and -not $fogPair.row.mac_address) { continue } # MAC-less adapter: nothing to verify Static
            if ("$($fogNic.MACAddressType)" -ne 'Static') { throw "adapter $($fogNic.Name) is not Static" }
            if ($fogPair.row.mac_address) {
              $fogWantHex = ($fogPair.row.mac_address -replace '[:-]', '')
              $fogHaveHex = "$($fogNic.MACAddress)" -replace '[:-]', ''
              if ($fogHaveHex -ne $fogWantHex) { throw "adapter $($fogNic.Name) carries the wrong MAC" }
            }
          }
          $fogDynamicLeft = @($fogState.Adapters | Where-Object { "$($_.MACAddressType)" -ne 'Static' -and "$($_.MACAddress)" })
          if ($fogDynamicLeft.Count -gt 0) {
            $fogNames = ($fogDynamicLeft | ForEach-Object { "$($_.Name)" }) -join ', '
            throw "adapters left Dynamic: $fogNames"
          }
          if ($null -ne $fogCloud -and [string]$fogVMRead.CloudId -ne [string]$fogCloud.Id) {
            throw 'the cloud assignment did not land'
          }
        }
      PS
    end

    # Step 10 — the start: ONLY when asked, the machine not already Running,
    # and nothing failed (the runner halts on a failed step before this one).
    def scvmm_finish_step_start(intent)
      <<~PS
        Fog-Step 'start_machine' 'machine' {
          #{intent[:start] ? '$true' : '$false'} -and $null -ne $fogState.VM -and "$($fogState.VM.Status)" -ne 'Running'
        } {
          $null = Start-SCVirtualMachine -VM $fogState.VM
        }
      PS
    end

    # The answer: ALWAYS normal JSON — the mapped VM row, the re-read adapter
    # rows, the step ledger, the completion flag. A failed step answers
    # completed false with the ledger intact; it never throws at the seam (the
    # plugin persists what succeeded, then raises).
    def scvmm_finish_answer
      scvmm = Fog::Hyperv::Utils::Scvmm
      <<~PS
        $fogOut = [PSCustomObject]@{
          vm = $(if ($fogState.VM) { $fogState.VM | Select-Object #{scvmm::SCVMM_VM_FIELDS} } else { $null })
          network_adapters = @($fogState.Adapters | Select-Object #{scvmm::SCVMM_ADAPTER_FIELDS})
          steps = @($fogState.Steps)
          completed = (-not $fogState.Failed)
        }
        Fog-ScvmmJson $fogOut
      PS
    end

    # One setting's differ-and-collect: the wished value (a PS literal) rides
    # the splat only when the machine's current value differs.
    def scvmm_finish_setting_diff(param, current_prop, value, bool: false)
      return '' if value.nil?

      wished =
        if bool
          value ? '$true' : '$false'
        else
          value.to_s
        end
      current = bool ? "([bool]$fogVM.#{current_prop})" : "$fogVM.#{current_prop}"
      <<~PS
        if (#{current} -ne #{wished}) { $fogSplat['#{param}'] = #{wished} }
      PS
    end

    # The owners differ by NAME ORDER — the failover priority kept verbatim,
    # never a sort.
    def scvmm_finish_owner_diff(owners)
      return '' if owners.empty?

      <<~PS
        $fogNowOwners = @($fogVM.ClusterPreferredOwner | Where-Object { $null -ne $_ } | ForEach-Object { "$($_.Name)" })
        $fogWantOwners = @($fogOwners | Where-Object { $null -ne $_ } | ForEach-Object { "$($_.Name)" })
        if (($fogNowOwners -join '|') -ne ($fogWantOwners -join '|')) { $fogSplat['ClusterPreferredOwner'] = $fogOwners }
      PS
    end

    private :scvmm_finish_setting_diff, :scvmm_finish_owner_diff
  end
end
