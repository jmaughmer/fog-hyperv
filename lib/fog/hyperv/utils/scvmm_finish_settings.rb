# frozen_string_literal: true

# The finisher steps after the adapters: the cloud, the settings, the check and the start.
module Fog::Hyperv::Utils::ScvmmFinish
  class << self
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
    # The memory bounds are left out when dynamic memory is off.
    def scvmm_finish_step_settings(intent)
      dyn = intent[:dynamic_memory_enabled]
      min, max = intent.values_at(:memory_minimum, :memory_maximum) unless dyn == false
      ha = intent[:highly_available]
      owners = intent[:preferred_owners]
      tpm = intent[:tpm_enabled]
      named = !dyn.nil? || !min.nil? || !max.nil? || !ha.nil? || !owners.empty? || !tpm.nil?
      <<~PS
        Fog-Step 'post_create_settings' 'dynamic memory, HA, preferred owners, TPM' { #{named ? '$true' : '$false'} } {
          $fogSplat = @{}
        #{scvmm_finish_setting_diff('DynamicMemoryEnabled', 'DynamicMemoryEnabled', dyn, bool: true)}
        #{scvmm_finish_setting_diff('DynamicMemoryMinimumMB', 'DynamicMemoryMinimumMB', min)}
        #{scvmm_finish_setting_diff('DynamicMemoryMaximumMB', 'DynamicMemoryMaximumMB', max)}
        #{scvmm_finish_setting_diff('HighlyAvailable', 'IsHighlyAvailable', ha, bool: true)}
        #{scvmm_finish_setting_diff('TPMEnabled', 'TPMEnabled', tpm, bool: true)}
        #{scvmm_finish_owner_diff(owners)}
          if ($fogSplat.Count -gt 0) {
            if ("$($fogVM.Status)" -notmatch 'Off|Stopped') {
              throw 'dynamic memory, HA, preferred-owner, and TPM settings require the machine Off'
            }
            if ($fogSplat.ContainsKey('TPMEnabled')) {
              if (@(Get-Command Set-SCVirtualMachine).Parameters.Keys -notcontains 'TPMEnabled') {
                throw 'TPM is not supported by Set-SCVirtualMachine on this SCVMM server'
              }
              if ($fogSplat['TPMEnabled'] -eq $true -and $fogVM.Generation -ne 2) {
                throw 'tpm_enabled requires generation 2 — a Gen 1 machine has no Trusted Platform Module'
              }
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
