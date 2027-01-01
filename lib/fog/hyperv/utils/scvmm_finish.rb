# frozen_string_literal: true

require 'fog/hyperv/utils/ps_quote'

# The script parts of finish_scvmm_vm. Values that the steps share live in a hashtable, because
# a plain variable set inside a step is lost when the step ends. The steps are in
# scvmm_finish_adapters.rb and scvmm_finish_settings.rb.
module Fog::Hyperv::Utils::ScvmmFinish
  class << self
    # All references resolve BEFORE step 1 mutates anything (the contract's
    # zero-changes promise): the machine (by either id), its adapters, the
    # cloud, the default MAC pool, every row's pools, the owners, the taken set.
    def scvmm_finish_resolutions(intent)
      scvmm = Fog::Hyperv::Utils::Scvmm
      existing = intent[:existing_adapter_ids].map { |id| Fog::Hyperv::Utils::PsQuote.quote(id.to_s) }
      [
        scvmm.require_vm_snippet(id: intent[:id], scvmm_id: intent[:scvmm_id]),
        '$fogAdapters = @(Get-SCVirtualNetworkAdapter -VM $fogVM -VMMServer $script:FogVmmServer)',
        "$fogExistingIds = @#{existing.empty? ? '()' : "(#{existing.join(', ')})"}",
        scvmm.scvmm_cloud_resolution(intent[:cloud]),
        '$fogTaken = @{}',
        scvmm_finish_default_pool(intent),
        scvmm_finish_row_pools(intent),
        scvmm.scvmm_owner_resolution(intent[:preferred_owners]),
        scvmm_finish_taken_seed(intent)
      ].reject { |part| part.to_s.strip.empty? }.join("\n")
    end

    # The default MAC pool: the named ref, or — host-group-only — the first
    # pool whose HostGroups property lists it. Its
    # grant rows seed the taken set, the step-3 idempotency source.
    def scvmm_finish_default_pool(intent)
      pool_ref = intent[:default_mac_pool].to_s.strip
      group_ref = intent[:host_group].to_s.strip
      return '' if pool_ref.empty? && group_ref.empty?

      lines = ['$fogDefaultMacPool = $null']
      if pool_ref.empty?
        lines << scvmm_finish_default_pool_by_group(group_ref)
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

    # Checks direct HostGroups match first; only queries Get-SCVMHostGroup to walk
    # ParentHostGroup up to All Hosts when no pool is assigned directly to the child group.
    def scvmm_finish_default_pool_by_group(group_ref)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(group_ref)
      <<~PS
        $fogAllMacPools = @(Get-SCMACAddressPool -VMMServer $script:FogVmmServer)
        $fogDefaultMacPool = $fogAllMacPools |
          Where-Object {
            @($_.HostGroups | Where-Object { $null -ne $_ -and ($_.Id -eq #{quoted} -or $_.Name -eq #{quoted}) }).Count -gt 0
          } | Select-Object -First 1
        if ($null -eq $fogDefaultMacPool) {
          $fogGroupTargets = @()
          $fogHostGroup = Get-SCVMHostGroup -VMMServer $script:FogVmmServer |
            Where-Object { $_.Id -eq #{quoted} -or $_.Name -eq #{quoted} } | Select-Object -First 1
          while ($null -ne $fogHostGroup) {
            $fogHostGroup = $fogHostGroup.ParentHostGroup
            if ($null -ne $fogHostGroup) {
              if ($null -ne $fogHostGroup.Id) { $fogGroupTargets += [string]$fogHostGroup.Id }
              if ($null -ne $fogHostGroup.Name) { $fogGroupTargets += [string]$fogHostGroup.Name }
            }
          }
          foreach ($fogTarget in $fogGroupTargets) {
            $fogDefaultMacPool = $fogAllMacPools |
              Where-Object {
                @($_.HostGroups | Where-Object { $null -ne $_ -and ($_.Id -eq $fogTarget -or $_.Name -eq $fogTarget) }).Count -gt 0
              } | Select-Object -First 1
            if ($null -ne $fogDefaultMacPool) { break }
          }
        }
        if ($null -eq $fogDefaultMacPool) {
          #{Fog::Hyperv::Utils::Scvmm.not_found_sentinel('MAC address pool serving host group', group_ref)}
          return
        }
      PS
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
      scan_server = !intent[:default_mac_pool].to_s.strip.empty? || !intent[:host_group].to_s.strip.empty?
      Fog::Hyperv::Utils::ScvmmMac.scvmm_mac_taken_seed_lines(
        macs: intent[:avoid_macs] + intent[:network_adapters].filter_map { |nic| nic[:mac_address] },
        scan_server: scan_server
      )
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
  end
end

# These files add to the module above, so they load after it.
require 'fog/hyperv/utils/scvmm_finish_adapters'
require 'fog/hyperv/utils/scvmm_finish_settings'
