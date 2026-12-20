# frozen_string_literal: true

require 'fog/hyperv/utils/ps_quote'

# The script behind edit_scvmm_vm_devices: look up every object, revoke held
# addresses, batch adapter and disk changes in one SCVMM job group, then apply
# them and report the resulting adapters. Fog-Step rows stop at the first failure.
module Fog::Hyperv::Utils::ScvmmDevices
  GIB = 1_073_741_824

  ADAPTER_SETTINGS = %i[
    vm_network vm_subnet port_classification vlans_enabled vlan_id mac_address mac_address_pool
    ipv4_address_pool ip_address ipv6_address_pool ip6_address
  ].freeze

  # The keys each action takes. An unknown key is refused, never dropped.
  ADAPTER_KEYS = {
    'remove' => %i[network_adapter_id revoke_ip_addresses],
    'set' => %i[network_adapter_id revoke_ip_addresses] + ADAPTER_SETTINGS,
    'add' => ADAPTER_SETTINGS
  }.freeze
  DRIVE_KEYS = {
    'remove' => %i[hard_disk_drive_id],
    'expand' => %i[hard_disk_drive_id size],
    'add' => %i[bus lun controller_type path file_name size]
  }.freeze

  FABRIC_PARAMETERS = { vm_network: 'VMNetwork', vm_subnet: 'VMSubnet', port_classification: 'PortClassification' }.freeze
  IP_GRANTS = { ipv4_address_pool: :ip_address, ipv6_address_pool: :ip6_address }.freeze

  # Validates every row and puts removals first, so an address, a MAC, or a
  # disk slot they free is available to the rows that follow.
  def scvmm_devices_intent(id:, scvmm_id:, network_adapters:, hard_drives:, storage_classification:)
    raise ArgumentError, 'edit_scvmm_vm_devices requires an id or an scvmm_id hint' if id.to_s.strip.empty? && scvmm_id.to_s.strip.empty?

    adapters = scvmm_devices_rows(network_adapters, ADAPTER_KEYS, :network_adapter_id).map { |row| adapter_values(row) }
    drives = scvmm_devices_rows(hard_drives, DRIVE_KEYS, :hard_disk_drive_id).map { |row| drive_values(row) }
    raise ArgumentError, 'edit_scvmm_vm_devices needs at least one change' if adapters.empty? && drives.empty?

    { id: id, scvmm_id: scvmm_id, storage_classification: storage_classification,
      network_adapters: adapters.each.with_index(1).map { |row, index| row.merge(index: index) },
      hard_drives: drives.each.with_index(1).map { |row, index| row.merge(index: index) } }
  end
  module_function :scvmm_devices_intent

  def scvmm_devices_body(intent)
    adapters = intent[:network_adapters]
    drives = intent[:hard_drives]
    storage_classification = intent[:storage_classification]
    # One lookup per distinct network, subnet, classification, and pool.
    seen = {}
    pools = {}
    [
      Fog::Hyperv::Utils::Scvmm.require_vm_snippet(id: intent[:id], scvmm_id: intent[:scvmm_id]),
      adapter_lookups(adapters, seen, pools),
      drive_lookups(drives, storage_classification),
      Fog::Hyperv::Utils::ScvmmFinish.scvmm_finish_runner,
      '$fogState.Written = @()',
      adapters.map { |row| adapter_revoke_steps(row) },
      batched_device_steps(adapters, drives, seen, storage_classification),
      post_apply_block(adapters),
      adapters.map { |row| adapter_grant_steps(row, pools) },
      dismiss_update_failed,
      scvmm_devices_answer
    ].flatten.reject { |part| part.to_s.strip.empty? }.join("\n")
  end
  module_function :scvmm_devices_body

  def scvmm_devices_rows(rows, allowed, id_key)
    rows = Array(rows).map do |row|
      action = row[:action].to_s
      keys = allowed[action]
      raise ArgumentError, "action must be one of #{allowed.keys.join(', ')}, not #{row[:action].inspect}" if keys.nil?

      unknown = row.keys - keys - [:action]
      raise ArgumentError, "the #{action} action does not take #{unknown.join(', ')}" if unknown.any?
      raise ArgumentError, "the #{action} action requires #{id_key}" if keys.include?(id_key) && blank?(row[id_key])

      row.merge(action: action)
    end
    ids = rows.filter_map { |row| row[id_key]&.to_s&.downcase }
    raise ArgumentError, "each #{id_key} may appear in one row only" if ids.uniq.size != ids.size

    allowed.keys.flat_map { |action| rows.select { |row| row[:action] == action } }
  end
  module_function :scvmm_devices_rows
  private_class_method :scvmm_devices_rows

  def adapter_values(row)
    mac = blank?(row[:mac_address]) ? nil : row[:mac_address]
    raise ArgumentError, 'an adapter takes a mac_address or a mac_address_pool, not both' if mac && !blank?(row[:mac_address_pool])

    mac &&= Fog::Hyperv::Utils::ScvmmMac.normalize_mac(mac, 'network adapter mac_address')
    row.merge(mac_address: mac, vlan_id: Fog::Hyperv::Utils::ScvmmMac.scvmm_vlan_id(row[:vlan_id]),
              revoke_ip_addresses: Array(row[:revoke_ip_addresses]).map(&:to_s).reject { |address| blank?(address) })
  end
  module_function :adapter_values
  private_class_method :adapter_values

  def drive_values(row)
    return row unless row[:action] == 'expand'

    bytes = Fog::Hyperv::Utils::Scvmm.whole_number(row[:size], 'size')
    unless bytes&.positive? && (bytes % GIB).zero?
      raise ArgumentError, "size must be a whole number of GiB in bytes, not #{row[:size].inspect}"
    end

    row.merge(size: bytes)
  end
  module_function :drive_values
  private_class_method :drive_values

  def blank?(value)
    value.to_s.strip.empty?
  end
  module_function :blank?
  private_class_method :blank?

  def quote(value)
    Fog::Hyperv::Utils::PsQuote.quote(value.to_s)
  end
  module_function :quote
  private_class_method :quote

  # ---- the lookups: no row may change anything before all of these answer ----

  def adapter_lookups(adapters, seen, pools)
    return [] if adapters.empty?

    existing = adapters.reject { |row| row[:action] == 'add' }
    parts = ['$fogAdapters = @(Get-SCVirtualNetworkAdapter -VM $fogVM -VMMServer $script:FogVmmServer)']
    parts << '$fogBeforeNicIds = @($fogAdapters | ForEach-Object { $_.Id })' if adapters.any? { |row| row[:action] == 'add' }
    existing.each { |row| parts << existing_adapter_lookup(row) }
    adapters.each do |row|
      parts << Fog::Hyperv::Utils::Scvmm.nic_object_resolutions(row.slice(*FABRIC_PARAMETERS.keys), seen: seen)
      parts << pool_lookup(pools, 'Get-SCMACAddressPool', row[:mac_address_pool], 'MAC address pool')
      IP_GRANTS.each_key { |key| parts << pool_lookup(pools, 'Get-SCStaticIPAddressPool', row[key], 'IP address pool') }
    end
    parts
  end
  module_function :adapter_lookups
  private_class_method :adapter_lookups

  def existing_adapter_lookup(row)
    scvmm = Fog::Hyperv::Utils::Scvmm
    nic = "fogNic#{row[:index]}"
    addresses = row[:revoke_ip_addresses].each.with_index(1).map do |address, number|
      scvmm.ip_allocation_snippet(var: "fogHeld#{row[:index]}x#{number}", nic: "$#{nic}", address: address)
    end
    [scvmm.require_object_snippet(cmdlet: '$fogAdapters', var: nic, ref: row[:network_adapter_id],
                                  label: 'virtual network adapter'), addresses]
  end
  module_function :existing_adapter_lookup
  private_class_method :existing_adapter_lookup

  def pool_lookup(pools, cmdlet, ref, label)
    return if blank?(ref) || pools.key?([cmdlet, ref.to_s])

    var = "fogPool#{pools.size + 1}"
    pools[[cmdlet, ref.to_s]] = "$#{var}"
    Fog::Hyperv::Utils::Scvmm.require_object_snippet(cmdlet: "#{cmdlet} -VMMServer $script:FogVmmServer", var: var, ref: ref,
                                                     label: label, matches: Fog::Hyperv::Utils::Scvmm.ref_matches(ref))
  end
  module_function :pool_lookup
  private_class_method :pool_lookup

  def drive_lookups(drives, storage_classification)
    scvmm = Fog::Hyperv::Utils::Scvmm
    existing = drives.reject { |row| row[:action] == 'add' }
    parts = []
    parts << '$fogDrives = @(Get-SCVirtualDiskDrive -VM $fogVM -VMMServer $script:FogVmmServer)' if existing.any?
    existing.each do |row|
      parts << scvmm.require_object_snippet(cmdlet: '$fogDrives', var: "fogDisk#{row[:index]}", ref: row[:hard_disk_drive_id],
                                            label: 'virtual hard disk drive')
      parts << shrink_guard(row) if row[:action] == 'expand'
    end
    parts << scvmm.scvmm_storage_classification_resolution(storage_classification) if drives.any? { |row| row[:action] == 'add' }
    parts
  end
  module_function :drive_lookups
  private_class_method :drive_lookups

  def shrink_guard(row)
    disk = "$fogDisk#{row[:index]}"
    <<~PS
      $fogCurSize = if ($null -ne #{disk}.VirtualHardDisk) { if (#{disk}.VirtualHardDisk.MaximumSize) { #{disk}.VirtualHardDisk.MaximumSize } else { #{disk}.VirtualHardDisk.Size } } else { 0 }
      if ($fogCurSize -ge #{row[:size]}) {
        Fog-ScvmmSentinel '#{Fog::Hyperv::Utils::Scvmm::REFUSED}' 'a drive already holds the requested size; a disk never shrinks'
        return
      }
    PS
  end
  module_function :shrink_guard
  private_class_method :shrink_guard

  # ---- the changes -----------------------------------------------------------

  def step(name, target, body, needed: '$true')
    "Fog-Step '#{name}' #{quote(target)} { #{needed} } {\n#{body.strip}\n}"
  end
  module_function :step
  private_class_method :step

  def batched_device_steps(adapters, drives, seen, storage_classification)
    steps = adapters.filter_map { |row| adapter_batch_step(row, seen) }
    steps.concat(drives.map { |row| drive_step(row, storage_classification) })
    return [] if steps.empty?

    apply = step('apply_device_changes', 'virtual machine',
                 '$null = Set-SCVirtualMachine -VM $fogVM -JobGroup $fogJobGroup')
    ['$fogJobGroup = [Guid]::NewGuid()', steps, apply]
  end
  module_function :batched_device_steps
  private_class_method :batched_device_steps

  def adapter_batch_step(row, seen)
    added = row[:action] == 'add'
    nic = added ? "$fogState.Nic#{row[:index]}" : "$fogNic#{row[:index]}"
    target = added ? "new adapter #{row[:index]}" : "adapter #{row[:network_adapter_id]}"
    if row[:action] == 'remove'
      return step('remove_adapter', target, "$null = #{nic} | Remove-SCVirtualNetworkAdapter -JobGroup $fogJobGroup")
    end

    adapter_write_step(row, nic, target, adapter_parameters(row, seen))
  end
  module_function :adapter_batch_step
  private_class_method :adapter_batch_step

  def adapter_revoke_steps(row)
    target = row[:action] == 'add' ? "new adapter #{row[:index]}" : "adapter #{row[:network_adapter_id]}"
    row[:revoke_ip_addresses].each_index.map { |position| revoke_step(row, position + 1, target) }
  end
  module_function :adapter_revoke_steps
  private_class_method :adapter_revoke_steps

  # An address the pool no longer lists is already released: the step skips.
  def revoke_step(row, number, target)
    held = "fogHeld#{row[:index]}x#{number}"
    step('revoke_ip_address', target, "$null = #{Fog::Hyperv::Utils::Scvmm.ip_revocation(held)}", needed: "$null -ne $#{held}")
  end
  module_function :revoke_step
  private_class_method :revoke_step

  def adapter_write_step(row, nic, target, parameters)
    return if row[:action] == 'set' && parameters.empty?

    if row[:action] == 'set'
      set = "$null = #{nic} | Set-SCVirtualNetworkAdapter -JobGroup $fogJobGroup #{parameters.join(' ')}"
      return step('set_adapter', target, set)
    end

    # A Generation 2 machine refuses the default adapter type.
    step('add_adapter', target, '$null = New-SCVirtualNetworkAdapter -VMMServer $script:FogVmmServer -JobGroup $fogJobGroup ' \
                                "#{(parameters + ['-Synthetic']).join(' ')}")
  end
  module_function :adapter_write_step
  private_class_method :adapter_write_step

  def adapter_grant_steps(row, pools)
    added = row[:action] == 'add'
    nic = added ? "$fogState.Nic#{row[:index]}" : "$fogNic#{row[:index]}"
    target = added ? "new adapter #{row[:index]}" : "adapter #{row[:network_adapter_id]}"
    steps = []
    pool = pools[['Get-SCMACAddressPool', row[:mac_address_pool].to_s]]
    steps << step('grant_mac_address', target, mac_grant(row, nic, pool)) if pool
    steps + ip_grant_steps(row, nic, target, pools)
  end
  module_function :adapter_grant_steps
  private_class_method :adapter_grant_steps

  def adapter_parameters(row, seen)
    scvmm = Fog::Hyperv::Utils::Scvmm
    fabric = FABRIC_PARAMETERS.filter_map do |key, parameter|
      "-#{parameter} #{scvmm.nic_object_var(key, row[key], seen)}" unless blank?(row[key])
    end
    fabric + scvmm.nic_param_parts(vlans_enabled: row[:vlans_enabled], vlan_id: row[:vlan_id],
                                   mac_address: row[:mac_address], mac_address_type: row[:mac_address] && 'Static')
  end
  module_function :adapter_parameters
  private_class_method :adapter_parameters

  # Reports the address that a row wrote, so that Foreman can keep the same one.
  def written_mac(row, nic, source: nic)
    mac = row[:mac_address] ? quote(row[:mac_address]) : "\"$(#{source}.MACAddress)\""
    "$fogState.Written += [PSCustomObject]@{ action = '#{row[:action]}'; id = \"$(#{nic}.Id)\"; " \
      "mac_address = #{mac}; from_pool = $#{!blank?(row[:mac_address_pool])} }"
  end
  module_function :written_mac
  private_class_method :written_mac

  # The grant assigns the pool's next address. An adapter that still reports
  # Dynamic afterwards is made Static with the address it was given.
  def mac_grant(row, nic, pool)
    <<~PS
      $null = Grant-SCMACAddress -MACAddressPool #{pool} -VirtualNetworkAdapter #{nic}
      $fogNow = Get-SCVirtualNetworkAdapter -VM $fogVM -VMMServer $script:FogVmmServer |
        Where-Object { $_.Id -eq #{nic}.Id } | Select-Object -First 1
      if (-not $fogNow.MACAddress) { throw 'the pool granted no MAC address' }
      if ("$($fogNow.MACAddressType)" -ne 'Static') {
        $null = $fogNow | Set-SCVirtualNetworkAdapter -MACAddress "$($fogNow.MACAddress)" -MACAddressType 'Static'
      }
      #{written_mac(row, nic, source: '$fogNow')}
    PS
  end
  module_function :mac_grant
  private_class_method :mac_grant

  def ip_grant_steps(row, nic, target, pools)
    IP_GRANTS.filter_map do |pool_key, address_key|
      pool = pools[['Get-SCStaticIPAddressPool', row[pool_key].to_s]]
      next unless pool

      address = blank?(row[address_key]) ? '' : " -IPAddress #{quote(row[address_key])}"
      step('grant_ip_address', target,
           "$null = Grant-SCIPAddress -VMMServer $script:FogVmmServer -StaticIPAddressPool #{pool} " \
           "-GrantToObjectType VirtualNetworkAdapter -GrantToObjectID #{nic}.Id#{address}")
    end
  end
  module_function :ip_grant_steps
  private_class_method :ip_grant_steps

  def drive_step(row, storage_classification)
    disk = "$fogDisk#{row[:index]}"
    target = "disk #{row[:hard_disk_drive_id]}"
    case row[:action]
    when 'remove' then step('remove_disk', target, "$null = #{disk} | Remove-SCVirtualDiskDrive -JobGroup $fogJobGroup")
    when 'expand'
      step('expand_disk', target,
           "$null = Expand-SCVirtualDiskDrive -VirtualDiskDrive #{disk} " \
           "-VirtualHardDiskSizeGB #{row[:size] / GIB} -JobGroup $fogJobGroup")
    else
      parts = Fog::Hyperv::Utils::Scvmm.scvmm_disk_drive_args(
        bus: row[:bus], lun: row[:lun], controller_type: row[:controller_type], path: row[:path],
        file_name: row[:file_name], size: row[:size], storage_classification: storage_classification
      )
      step('add_disk', "new disk #{row[:file_name]}",
           "$null = New-SCVirtualDiskDrive -VMMServer $script:FogVmmServer -JobGroup $fogJobGroup #{parts.join(' ')}")
    end
  end
  module_function :drive_step
  private_class_method :drive_step

  def post_apply_block(adapters)
    added = adapters.select { |row| row[:action] == 'add' }
    mac_sets = adapters.select { |row| row[:action] == 'set' && row[:mac_address] }
    return '' if added.empty? && mac_sets.empty?

    lines = mac_sets.map { |row| written_mac(row, "$fogNic#{row[:index]}") }
    if added.any?
      lines << '$fogAfterNics = @(Get-SCVirtualNetworkAdapter -VM $fogVM -VMMServer $script:FogVmmServer)'
      lines << '$fogAddedNics = @($fogAfterNics | Where-Object { $fogBeforeNicIds -notcontains $_.Id })'
      lines << '$fogUsedAdded = @()'
      added.each { |row| lines << added_adapter_resolution(row) }
    end
    "if (-not $fogState.Failed) {\n#{lines.join("\n")}\n}"
  end
  module_function :post_apply_block
  private_class_method :post_apply_block

  def added_adapter_resolution(row)
    nic = "$fogState.Nic#{row[:index]}"
    pick = if row[:mac_address]
             bare = row[:mac_address].delete(':').downcase
             mac_match = "(\"$($_.MACAddress)\".ToLower() -replace '[:-]', '') -eq '#{bare}'"
             [
               "$fogPick = $fogAddedNics | Where-Object { $fogUsedAdded -notcontains $_.Id -and #{mac_match} } | Select-Object -First 1",
               'if ($null -eq $fogPick) { $fogPick = $fogAddedNics | ' \
               'Where-Object { $fogUsedAdded -notcontains $_.Id } | Select-Object -First 1 }',
               "if ($null -eq $fogPick) { $fogPick = $fogAfterNics | Where-Object { #{mac_match} } | Select-Object -First 1 }",
               'if ($null -eq $fogPick) { $fogPick = $fogAfterNics | Select-Object -First 1 }'
             ]
           else
             [
               '$fogPick = $fogAddedNics | Where-Object { $fogUsedAdded -notcontains $_.Id } | Select-Object -First 1',
               'if ($null -eq $fogPick) { $fogPick = $fogAfterNics | Select-Object -First 1 }'
             ]
           end
    pick << "#{nic} = $fogPick"
    pick << 'if ($null -ne $fogPick) { $fogUsedAdded += $fogPick.Id }'
    pick << "if ($null -ne #{nic}) { #{written_mac(row, nic)} }" if blank?(row[:mac_address_pool])
    pick.join("\n")
  end
  module_function :added_adapter_resolution
  private_class_method :added_adapter_resolution

  def dismiss_update_failed
    <<~PS
      if ($fogState.Failed) {
        try {
          $fogFresh = Get-SCVirtualMachine -VMMServer $script:FogVmmServer -ID $fogVM.ID -ErrorAction SilentlyContinue
          if ($null -ne $fogFresh -and "$($fogFresh.Status)" -eq 'UpdateFailed') {
            $null = Repair-SCVirtualMachine -VM $fogFresh -Dismiss -ErrorAction SilentlyContinue
          }
        } catch { }
      }
    PS
  end
  module_function :dismiss_update_failed
  private_class_method :dismiss_update_failed

  def scvmm_devices_answer
    <<~PS
      $fogOut = [PSCustomObject]@{
        steps = @($fogState.Steps); network_adapters = @($fogState.Written); completed = (-not $fogState.Failed)
      }
      Fog-ScvmmJson $fogOut
    PS
  end
  module_function :scvmm_devices_answer
  private_class_method :scvmm_devices_answer
end
