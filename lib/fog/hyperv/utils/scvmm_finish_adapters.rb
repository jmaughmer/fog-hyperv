# frozen_string_literal: true

# The finisher steps for the adapters: MAC addresses, pool addresses and VLANs.
module Fog::Hyperv::Utils::ScvmmFinish
  class << self
    # Step 1 — pairing: rows to live adapters by normalized MAC; rows
    # without a MAC pair with the unclaimed remainder by order (existing ids
    # filtered out). Any unmatched row fails the run; the
    # unpaired live adapters are the extras of step 4.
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
            $null = $fogRow | Add-Member -NotePropertyName 'paired' -NotePropertyValue $true
            $fogState.Pairs += [PSCustomObject]@{ row = $fogRow; adapter = $fogHits[0] }
          }
          $fogFallbackRows = @($fogRows | Where-Object { -not $_.paired })
          $fogRemain = @($fogAdapters | Where-Object {
            -not $fogPairedIds.ContainsKey([string]$_.Id) -and $fogExistingIds -notcontains [string]$_.Id
          })
          if ($fogFallbackRows.Count -gt 0 -and $fogFallbackRows.Count -ne $fogRemain.Count) {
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
    # (a row without one keeps the address it has). Writes only a type or an address that
    # differs.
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

    # Step 3: register the static MAC in its pool, unless the pool already lists it (a retry).
    # The grants are read and compared here, because no parameter set takes both a pool and an
    # address.
    def scvmm_finish_step_grants(intent)
      count = intent[:network_adapters].count { |nic| !nic[:mac_address_pool].to_s.strip.empty? }
      <<~PS
        Fog-Step 'grant_pool_records' '#{count} pool grant(s)' { #{count} -gt 0 } {
          $fogPoolGrants = @{}
          foreach ($fogPair in $fogState.Pairs) {
            $fogKey = $fogPair.row.mac_pool_key
            if (-not $fogKey) { continue }
            $fogPool = $fogRowPools[$fogKey]
            $fogHex = if ($fogPair.row.mac_address) { ($fogPair.row.mac_address -replace '[:-]', '') }
                      else { "$($fogPair.adapter.MACAddress)" -replace '[:-]', '' }
            if (-not $fogHex) { continue } # pool row with no address anywhere: nothing to grant
            $fogPoolId = [string]$fogPool.ID
            if (-not $fogPoolGrants.ContainsKey($fogPoolId)) {
              $fogPoolGrants[$fogPoolId] = @{}
              foreach ($fogGrant in @(Get-SCMACAddress -VMMServer $script:FogVmmServer -MACAddressPool $fogPool)) {
                $fogRowHex = $null
                foreach ($prop in @('Address', 'MACAddress')) {
                  if ($fogGrant.PSObject.Properties[$prop]) {
                    $fogRowHex = ("$($fogGrant.$prop)" -replace '[:-]', '')
                    break
                  }
                }
                if (-not [string]::IsNullOrEmpty($fogRowHex)) {
                  $fogPoolGrants[$fogPoolId][$fogRowHex.ToUpperInvariant()] = $true
                }
              }
            }
            if (-not $fogPoolGrants[$fogPoolId].ContainsKey($fogHex.ToUpperInvariant())) {
              $fogGrantMac = if ($fogPair.row.mac_address) { $fogPair.row.mac_address }
                             else { "$($fogPair.adapter.MACAddress)" }
              $null = Grant-SCMACAddress -MACAddressPool $fogPool -VirtualNetworkAdapter $fogPair.adapter -MACAddress $fogGrantMac
              $fogPoolGrants[$fogPoolId][$fogHex.ToUpperInvariant()] = $true
            }
          }
        }
      PS
    end

    # Step 4 — pin the extras: any unpaired live adapter that is still Dynamic gets a free address
    # of the default pool.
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
            $fogPickedHex = $fogPickedMac -replace '[:-]', ''
            $fogListed = @(Get-SCMACAddress -VMMServer $script:FogVmmServer -MACAddressPool $fogMacPool |
              Where-Object {
                $fogRowHex = $null
                foreach ($prop in @('Address', 'MACAddress')) {
                  if ($_.PSObject.Properties[$prop]) { $fogRowHex = ("$($_.$prop)" -replace '[:-]', ''); break }
                }
                $fogRowHex -eq $fogPickedHex
              })
            if ($fogListed.Count -eq 0) {
              $null = Grant-SCMACAddress -MACAddressPool $fogMacPool -VirtualNetworkAdapter $fogExtra -MACAddress $fogPickedMac
            }
            $fogExtraIndex++
          }
        }
      PS
    end

    # Step 5 — VLANs: the requested id only when it differs (the create-time
    # VLAN as fallback). -VLanEnabled needs a value, because it is a Nullable[bool].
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

    # Step 6: IP addresses, IPv4 then IPv6. A named address is granted only when the family does
    # not hold it, an automatic one only when the family holds none, so a retry never grants
    # twice.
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
  end
end
