# frozen_string_literal: true

require 'fog/hyperv/utils/ps_quote'

# The SCVMM static-MAC and VLAN machinery the compound create composes —
# split from the projection module so both stay inside their length budgets:
# the MAC normalization every surface rides, the 802.1Q VLAN validation, and
# the MAC picker (taken-set seeding + the deterministic range walk).
module Fog::Hyperv::Utils::ScvmmMac
  # The 802.1Q VLAN id range — 0 is priority-tagging and 4095 reserved, so
  # both refuse pre-wire rather than ride the wire's own refusal.
  VLAN_RANGE = (1..4094)

  class << self
    # The static-MAC normalization every MAC surface rides: separators out,
    # exactly 12 hex digits validated, the all-zeros MAC refused, the
    # canonical lowercase colon form out (the plugin's match path compares
    # through the same normalization).
    def normalize_mac(raw, option)
      hex = raw.to_s.strip.gsub(/[:-]/, '')
      raise ArgumentError, "#{option} must be a 12-hex-digit MAC, not #{raw.inspect}" unless hex.match?(/\A\h{12}\z/i)
      raise ArgumentError, "#{option} cannot be the all-zeros MAC" if hex.to_i(16).zero?

      hex.downcase.scan(/.{2}/).join(':')
    end

    def scvmm_vlan_id(value)
      id = Fog::Hyperv::Utils::Scvmm.whole_number(value, 'vlan_id')
      return nil if id.nil?
      raise ArgumentError, "vlan_id must be within #{VLAN_RANGE}, not #{value.inspect}" unless VLAN_RANGE.include?(id)

      id
    end

    # The MAC and VLAN part of one new adapter, as [PowerShell lines, parameter pairs]. Every
    # adapter gets a known static MAC, the caller's or one from the pool, so Foreman can match
    # it at once.
    def scvmm_nic_mac_vlan_args(nic, index:, seed:)
      lines = []
      args = {}
      if nic[:mac_address]
        lines << "$fogChosenMacs += [PSCustomObject]@{ index = #{index}; mac_address = " \
                 "#{Fog::Hyperv::Utils::PsQuote.quote(nic[:mac_address])}; mac_address_pool_id = $null }"
        args[:MACAddress] = Fog::Hyperv::Utils::PsQuote.quote(nic[:mac_address])
      elsif !nic[:mac_address_pool].to_s.strip.empty?
        lines << scvmm_mac_pick_block(index: index, pool: nic[:mac_address_pool], seed: seed)
        args[:MACAddress] = '$fogPickedMac'
      end
      args[:MACAddressType] = "'Static'" if args[:MACAddress]
      unless nic[:vlan_id].nil?
        # @note VLanEnabled is Nullable[bool] — it rides the value
        # form, never the bare switch.
        args[:VLanEnabled] = '$true'
        args[:VLanID] = nic[:vlan_id]
      end
      [lines, args]
    end

    # Picks static MACs for the new adapters. Addresses in use are collected first; then each
    # adapter walks its pool from an offset that depends on the name, without listing the range
    # (pools hold millions). A chosen address counts as used at once; an unusable or full pool
    # is refused before any change.
    def scvmm_mac_taken_seed_lines(macs:, scan_server:)
      seeds = Array(macs).map do |mac|
        "$fogTaken[#{Fog::Hyperv::Utils::PsQuote.quote(mac.to_s.gsub(/[:-]/, ''))}] = $true"
      end
      adapter_seed = scan_server ? <<~PS : ''
        foreach ($m in @(Get-SCVirtualNetworkAdapter -VMMServer $script:FogVmmServer -All | Where-Object { $_.MACAddress } | ForEach-Object { "$($_.MACAddress)" })) {
          $h = $m -replace '[:-]', ''
          if ($h -match '^[0-9a-fA-F]{12}$') { $fogTaken[$h] = $true }
        }
      PS
      [seeds.join("\n"), adapter_seed].reject(&:empty?).join("\n")
    end

    def scvmm_mac_init_block(intent)
      nics = intent[:network_adapters]
      return '' unless nics.any? { |nic| nic[:mac_address] || !nic[:mac_address_pool].to_s.strip.empty? }

      seed_lines = scvmm_mac_taken_seed_lines(
        macs: intent[:avoid_macs] + nics.filter_map { |nic| nic[:mac_address] },
        scan_server: nics.any? { |nic| !nic[:mac_address_pool].to_s.strip.empty? }
      )
      <<~PS
        $fogChosenMacs = @()
        $fogTaken = @{}
        #{seed_lines}
      PS
    end

    def scvmm_mac_pick_block(index:, pool:, seed:)
      <<~PS
        #{scvmm_mac_resolve_block(pool)}
        #{scvmm_mac_walk_block(index: index, seed: seed)}
      PS
    end

    # The pool resolution — memoized per ref across the NICs, so two pool NICs
    # resolve once — and the resolved pool's grant seeding.
    def scvmm_mac_resolve_block(pool)
      quoted_pool = Fog::Hyperv::Utils::PsQuote.quote(pool.to_s)
      <<~PS
        if ($null -eq $fogMacPool -or $fogMacPoolRef -ne #{quoted_pool}) {
          $fogMacPool = Get-SCMACAddressPool -VMMServer $script:FogVmmServer |
            Where-Object { $_.Name -eq #{quoted_pool} -or $_.Id -eq #{quoted_pool} } | Select-Object -First 1
          if ($null -eq $fogMacPool) {
            #{Fog::Hyperv::Utils::Scvmm.not_found_sentinel('MAC address pool', pool)}
            return
          }
          $fogMacPoolRef = #{quoted_pool}
          #{scvmm_mac_grant_seed_lines('$fogMacPool')}
        }
      PS
    end

    # The taken-set seeding from a pool's grant rows: @note The grant-row
    # property is unmeasured (the lab pool holds no grants) — read the two
    # candidate names defensively; every grant binds an adapter, so the
    # live-adapter seed already covers it.
    def scvmm_mac_grant_seed_lines(pool_expr)
      <<~PS
        foreach ($row in @(Get-SCMACAddress -VMMServer $script:FogVmmServer -MACAddressPool #{pool_expr})) {
          $value = $null
          foreach ($prop in @('Address', 'MACAddress')) {
            if ($row.PSObject.Properties[$prop]) { $value = $row.$prop; break }
          }
          $h = "$value" -replace '[:-]', ''
          if ($h -match '^[0-9a-fA-F]{12}$') { $fogTaken[$h] = $true }
        }
      PS
    end

    # Walks a pool from an offset given by the seed. On failure the create answers a sentinel
    # and the finisher throws, because its answer is always the list of steps. A seed_expression
    # is PowerShell, the seed a quoted literal. The finisher passes no +chosen+: += with an
    # object fails inside its loop.
    def scvmm_mac_walk_block(index:, seed:, on_failure: :sentinel, seed_expression: nil, chosen: true)
      seed_src = seed_expression || Fog::Hyperv::Utils::PsQuote.quote(seed.to_s)
      append = if chosen
                 "\n$fogChosenMacs += [PSCustomObject]@{ index = #{index}; mac_address = $fogPickedMac; " \
                   'mac_address_pool_id = [string]$fogMacPool.Id }'
               else
                 ''
               end
      <<~PS
        $fogRangeStart = ($fogMacPool.MACAddressRangeStart -replace '[:-]', '')
        $fogRangeEnd = ($fogMacPool.MACAddressRangeEnd -replace '[:-]', '')
        if ($fogRangeStart -notmatch '^[0-9a-fA-F]{12}$' -or $fogRangeEnd -notmatch '^[0-9a-fA-F]{12}$') {
          #{scvmm_mac_walk_failure('the MAC address pool carries an unusable address range', on_failure)}
        }
        $fogStart = [Convert]::ToUInt64($fogRangeStart, 16)
        $fogEnd = [Convert]::ToUInt64($fogRangeEnd, 16)
        if ($fogEnd -lt $fogStart) {
          #{scvmm_mac_walk_failure('the MAC address pool carries an inverted address range', on_failure)}
        }
        $fogSpan = $fogEnd - $fogStart
        $fogSeed = [uint64]0
        foreach ($ch in #{seed_src}.ToCharArray()) {
          $fogSeed = [uint64](($fogSeed * 31 + [int][char]$ch) % ($fogSpan + 1))
        }
        $fogPickedMac = $null
        $fogCursor = $fogStart + $fogSeed
        $fogScanned = [uint64]0
        while ($null -eq $fogPickedMac -and $fogScanned -le $fogSpan) {
          $fogScanned++
          $fogHex = '{0:x12}' -f ($fogCursor -band [uint64]0xFFFFFFFFFFFF)
          $fogCursor = if ($fogCursor -ge $fogEnd) { $fogStart } else { $fogCursor + 1 }
          if ($fogHex -eq '000000000000') { continue }
          if ($fogTaken.ContainsKey($fogHex)) { continue }
          $fogTaken[$fogHex] = $true
          $fogPickedMac = ($fogHex -replace '(.{2})', '$1:') -replace ':$', ''
        }
        if ($null -eq $fogPickedMac) {
          #{scvmm_mac_walk_failure('the MAC address pool is exhausted — every address in its range is taken', on_failure)}
        }#{append}
      PS
    end

    # One failure exit for the walk: the sentinel plus return halts the create
    # body before any mutation composes; the throw rides the finisher's step
    # runner, which records the step as failed and halts the remaining steps.
    def scvmm_mac_walk_failure(message, on_failure)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(message)
      return "throw #{quoted}" if on_failure == :throw

      "Fog-ScvmmSentinel '#{Fog::Hyperv::Utils::Scvmm::REFUSED}' #{quoted}\n  return"
    end

    private :scvmm_mac_resolve_block, :scvmm_mac_walk_failure
  end
end
