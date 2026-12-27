# frozen_string_literal: true

require 'fog/hyperv/utils/ps_quote'

# The script behind edit_scvmm_vm_devices: every adapter and disk change of one
# machine edit. All lookups run before the first change, so a missing object
# changes nothing. The changes run as Fog-Step rows; the first failed row stops the rest.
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
  INDIVIDUAL_ADAPTER_KEYS = {
    'remove' => ADAPTER_KEYS['remove'],
    'set' => ADAPTER_KEYS['set'] + %i[logical_network mac_address_type],
    'add' => ADAPTER_SETTINGS + %i[logical_network mac_address_type]
  }.freeze
  DRIVE_KEYS = {
    'remove' => %i[hard_disk_drive_id],
    'expand' => %i[hard_disk_drive_id size],
    'add' => %i[bus lun controller_type path file_name size disk_type]
  }.freeze

  FABRIC_PARAMETERS = {
    vm_network: 'VMNetwork', vm_subnet: 'VMSubnet', logical_network: 'LogicalNetwork',
    port_classification: 'PortClassification'
  }.freeze
  IP_GRANTS = { ipv4_address_pool: :ip_address, ipv6_address_pool: :ip6_address }.freeze
  DISMISS_UPDATE_FAILED = <<~'PS'
    if ($fogState.Failed) {
      try {
        $fogFresh = Get-SCVirtualMachine -VMMServer $script:FogVmmServer -ID $fogVM.ID -ErrorAction SilentlyContinue
        if ($null -ne $fogFresh -and "$($fogFresh.Status)" -eq 'UpdateFailed') {
          $null = Repair-SCVirtualMachine -VM $fogFresh -Dismiss -ErrorAction SilentlyContinue
        }
      } catch { }
    }
  PS

  # The request adapters share one execution surface; script composition stays with the compound device owner below.
  module Execution
    # rubocop:disable-next Metrics/ParameterLists -- the device contract names every parameter
    def scvmm_devices_execute(id:, scvmm_id:, network_adapters:, hard_drives:, storage_classification:,
                              adapter_keys: ADAPTER_KEYS, mode: :compound, &block)
      intent = scvmm_devices_intent(id: id, scvmm_id: scvmm_id, network_adapters: network_adapters,
                                    hard_drives: hard_drives, storage_classification: storage_classification,
                                    adapter_keys: adapter_keys, mode: mode)
      reply = block.call(scvmm_devices_body(intent))
      return scvmm_devices_reply(reply) if mode == :compound

      scvmm_nic_reply(reply, action: intent[:network_adapters].first[:action])
    end

    def scvmm_nic_execute(action:, id:, scvmm_id: nil, network_adapter_id: nil, **settings, &block)
      row = settings.merge(action: action)
      row[:network_adapter_id] = network_adapter_id unless network_adapter_id.nil?
      scvmm_devices_execute(id: id, scvmm_id: scvmm_id, network_adapters: [row], hard_drives: [],
                            storage_classification: nil, adapter_keys: INDIVIDUAL_ADAPTER_KEYS, mode: :nic, &block)
    end

    private

    # Validates every row and puts removals first, so an address, a MAC, or a
    # disk slot they free is available to the rows that follow.
    # rubocop:disable-next Metrics/ParameterLists -- the device contract names every parameter
    def scvmm_devices_intent(id:, scvmm_id:, network_adapters:, hard_drives:, storage_classification:,
                             adapter_keys: ADAPTER_KEYS, mode: :compound)
      raise ArgumentError, 'edit_scvmm_vm_devices requires an id or an scvmm_id hint' if id.to_s.strip.empty? && scvmm_id.to_s.strip.empty?

      adapters = scvmm_devices_rows(network_adapters, adapter_keys, :network_adapter_id).map do |row|
        adapter_values(row, compound: mode == :compound)
      end
      drives = scvmm_devices_rows(hard_drives, DRIVE_KEYS, :hard_disk_drive_id).map { |row| drive_values(row) }
      raise ArgumentError, 'edit_scvmm_vm_devices needs at least one change' if adapters.empty? && drives.empty?

      { id: id, scvmm_id: scvmm_id, storage_classification: storage_classification, mode: mode,
        network_adapters: adapters.each.with_index(1).map { |row, index| row.merge(index: index) },
        hard_drives: drives.each.with_index(1).map { |row, index| row.merge(index: index) } }
    end

    def scvmm_devices_body(intent)
      adapters = intent[:network_adapters]
      drives = intent[:hard_drives]
      # One lookup per distinct network, subnet, classification, and pool.
      seen = {}
      pools = {}
      [
        Fog::Hyperv::Utils::Scvmm.require_vm_snippet(id: intent[:id], scvmm_id: intent[:scvmm_id]),
        adapter_lookups(adapters, seen, pools),
        drive_lookups(drives, intent[:storage_classification]),
        Fog::Hyperv::Utils::ScvmmFinish.scvmm_finish_runner,
        '$fogState.Written = @()',
        adapters.map { |row| adapter_steps(row, seen, pools) },
        drives.map { |row| drive_step(row, intent[:storage_classification]) },
        (DISMISS_UPDATE_FAILED if intent[:mode] == :compound),
        (intent[:mode] == :compound ? scvmm_devices_answer : scvmm_nic_answer(intent))
      ].flatten.reject { |part| part.to_s.strip.empty? }.join("\n")
    end

    def scvmm_nic_answer(intent)
      row = intent[:network_adapters].first
      nic = "$fogState.Nic#{row[:index]}"
      projection = if row[:action] == 'remove'
                     'removed = (-not $fogState.Failed)'
                   else
                     "network_adapter = $(if ($null -ne #{nic}) { #{nic} | Select-Object " \
                       "#{Fog::Hyperv::Utils::Scvmm::SCVMM_ADAPTER_FIELDS} } else { $null })"
                   end
      <<~PS
        $fogOut = [PSCustomObject]@{
          #{projection}
          steps = @($fogState.Steps); network_adapters = @($fogState.Written); completed = (-not $fogState.Failed)
        }
        Fog-ScvmmJson $fogOut
      PS
    end

    def scvmm_devices_reply(reply)
      { steps: Fog::Hyperv.wrap_rows(reply[:steps]), network_adapters: Fog::Hyperv.wrap_rows(reply[:network_adapters]),
        completed: reply[:completed] }
    end

    def scvmm_nic_reply(reply, action:)
      if reply[:completed] == false
        failed = Fog::Hyperv.wrap_rows(reply[:steps]).find { |step| step[:result] == 'failed' }
        message = failed && failed[:message].to_s
        raise Fog::Hyperv::Errors::ServiceError, (message.to_s.strip.empty? ? 'SCVMM device edit did not complete' : message)
      end
      return { removed: true } if action == 'remove'

      Fog::Hyperv::Utils::Scvmm.adapter_row(reply[:network_adapter])
    end

    def adapter_capture_fallback(row)
      fallback = Fog::Hyperv::Utils::Scvmm.require_object_snippet(
        cmdlet: 'Get-SCVirtualNetworkAdapter -VM $fogVM -VMMServer $script:FogVmmServer', var: "fogState.Nic#{row[:index]}",
        ref: row[:network_adapter_id], label: 'virtual network adapter'
      )
      "if (-not $fogState.Failed -and $null -eq $fogState.Nic#{row[:index]}) {\n#{fallback.strip}\n}"
    end
  end
  extend Execution

  class << self
    private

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

    def adapter_values(row, compound: false)
      mac = blank?(row[:mac_address]) ? nil : row[:mac_address]
      raise ArgumentError, 'an adapter takes a mac_address or a mac_address_pool, not both' if mac && !blank?(row[:mac_address_pool])

      mac &&= Fog::Hyperv::Utils::ScvmmMac.normalize_mac(mac, 'network adapter mac_address') if compound
      vlan_id = compound ? Fog::Hyperv::Utils::ScvmmMac.scvmm_vlan_id(row[:vlan_id]) : single_nic_vlan_id(row[:vlan_id])
      row.merge(mac_address: mac, vlan_id: vlan_id,
                mac_address_type: compound && mac ? 'Static' : row[:mac_address_type],
                capture: !compound && row[:action] == 'set', single: !compound,
                revoke_ip_addresses: Array(row[:revoke_ip_addresses]).map(&:to_s).reject { |address| blank?(address) })
    end

    def single_nic_vlan_id(value)
      parsed = Fog::Hyperv::Utils::Scvmm.whole_number(value, 'vlan_id')
      return nil if parsed.nil?
      return parsed if parsed.between?(0, 4094)

      raise ArgumentError, "vlan_id must be within 0..4094, not #{value.inspect}"
    end

    def drive_values(row)
      return row unless row[:action] == 'expand'

      bytes = Fog::Hyperv::Utils::Scvmm.whole_number(row[:size], 'size')
      unless bytes&.positive? && (bytes % GIB).zero?
        raise ArgumentError, "size must be a whole number of GiB in bytes, not #{row[:size].inspect}"
      end

      row.merge(size: bytes)
    end

    def blank?(value)
      value.to_s.strip.empty?
    end

    def quote(value)
      Fog::Hyperv::Utils::PsQuote.quote(value.to_s)
    end

    # ---- the lookups: no row may change anything before all of these answer ----

    def adapter_lookups(adapters, seen, pools)
      existing = adapters.reject { |row| row[:action] == 'add' }
      parts = []
      parts << '$fogAdapters = @(Get-SCVirtualNetworkAdapter -VM $fogVM -VMMServer $script:FogVmmServer)' if existing.any?
      existing.each { |row| parts << existing_adapter_lookup(row) }
      adapters.each do |row|
        parts << Fog::Hyperv::Utils::Scvmm.nic_object_resolutions(row.slice(*FABRIC_PARAMETERS.keys), seen: seen)
        parts << pool_lookup(pools, 'Get-SCMACAddressPool', row[:mac_address_pool], 'MAC address pool')
        IP_GRANTS.each_key { |key| parts << pool_lookup(pools, 'Get-SCStaticIPAddressPool', row[key], 'IP address pool') }
      end
      parts
    end

    def existing_adapter_lookup(row)
      scvmm = Fog::Hyperv::Utils::Scvmm
      nic = row[:single] ? 'fogNic' : "fogNic#{row[:index]}"
      addresses = row[:revoke_ip_addresses].each.with_index(1).map do |address, number|
        scvmm.ip_allocation_snippet(var: "fogHeld#{row[:index]}x#{number}", nic: "$#{nic}", address: address)
      end
      [scvmm.require_object_snippet(cmdlet: '$fogAdapters', var: nic, ref: row[:network_adapter_id],
                                    label: 'virtual network adapter'), addresses]
    end

    def pool_lookup(pools, cmdlet, ref, label)
      # Pool refs are id-or-name; case variants of one ref share a single lookup.
      key = [cmdlet, ref.to_s.downcase]
      return if blank?(ref) || pools.key?(key)

      var = "fogPool#{pools.size + 1}"
      pools[key] = "$#{var}"
      Fog::Hyperv::Utils::Scvmm.require_object_snippet(cmdlet: "#{cmdlet} -VMMServer $script:FogVmmServer", var: var, ref: ref,
                                                       label: label, matches: Fog::Hyperv::Utils::Scvmm.ref_matches(ref))
    end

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

    # ---- the changes -----------------------------------------------------------

    def step(name, target, body, needed: '$true')
      "Fog-Step '#{name}' #{quote(target)} { #{needed} } {\n#{body.strip}\n}"
    end

    # An added adapter lives on the runner's hashtable: a plain variable set
    # inside a step does not outlive the step.
    def adapter_steps(row, seen, pools)
      added = row[:action] == 'add'
      nic = row[:single] ? '$fogNic' : "$fogNic#{row[:index]}"
      nic = "$fogState.Nic#{row[:index]}" if added && !row[:single]
      target = added ? "new adapter #{row[:index]}" : "adapter #{row[:network_adapter_id]}"
      steps = row[:revoke_ip_addresses].each_index.map { |position| revoke_step(row, position + 1, target) }
      return steps << step('remove_adapter', target, "$null = #{nic} | Remove-SCVirtualNetworkAdapter") if row[:action] == 'remove'

      steps.concat(Array(adapter_write_step(row, nic, target, adapter_parameters(row, seen))))
      pool = pools[['Get-SCMACAddressPool', row[:mac_address_pool].to_s.downcase]]
      steps << step('grant_mac_address', target, mac_grant(row, nic, pool)) if pool
      steps + ip_grant_steps(row, nic, target, pools)
    end

    # An address the pool no longer lists is already released: the step skips.
    def revoke_step(row, number, target)
      held = "fogHeld#{row[:index]}x#{number}"
      step('revoke_ip_address', target, "$null = #{Fog::Hyperv::Utils::Scvmm.ip_revocation(held)}", needed: "$null -ne $#{held}")
    end

    def adapter_write_step(row, nic, target, parameters)
      if row[:action] == 'set'
        return row[:single] ? "$fogState.Nic#{row[:index]} = $fogNic" : nil if parameters.empty?

        if row[:capture]
          set = "$fogState.Nic#{row[:index]} = #{nic} | Set-SCVirtualNetworkAdapter #{parameters.join(' ')}"
          write = [set, (written_mac(row, nic) if row[:mac_address])].compact.join("\n")
          return [step('set_adapter', target, write), adapter_capture_fallback(row)]
        end

        set = "$null = #{nic} | Set-SCVirtualNetworkAdapter #{parameters.join(' ')}"
        return step('set_adapter', target, [set, (written_mac(row, nic) if row[:mac_address])].compact.join("\n"))
      end

      # A Generation 2 machine refuses the default adapter type.
      state = row[:single] ? "$fogState.Nic#{row[:index]} = $fogNic" : ''
      step('add_adapter', target, <<~PS)
        #{nic} = New-SCVirtualNetworkAdapter -VM $fogVM #{(parameters + ['-Synthetic']).join(' ')}
        if ($null -eq #{nic}) { throw 'SCVMM answered no adapter for the add' }
        #{state}
        #{written_mac(row, nic) if blank?(row[:mac_address_pool])}
      PS
    end

    def adapter_parameters(row, seen)
      scvmm = Fog::Hyperv::Utils::Scvmm
      fabric = FABRIC_PARAMETERS.filter_map do |key, parameter|
        "-#{parameter} #{scvmm.nic_object_var(key, row[key], seen)}" unless blank?(row[key])
      end
      fabric + scvmm.nic_param_parts(vlans_enabled: row[:vlans_enabled], vlan_id: row[:vlan_id],
                                     mac_address: row[:mac_address], mac_address_type: row[:mac_address_type])
    end

    # Reports the address that a row wrote, so that Foreman can keep the same one.
    def written_mac(row, nic, source: nic)
      mac = row[:mac_address] ? quote(row[:mac_address]) : "\"$(#{source}.MACAddress)\""
      "$fogState.Written += [PSCustomObject]@{ action = '#{row[:action]}'; id = \"$(#{nic}.Id)\"; " \
        "mac_address = #{mac}; from_pool = $#{!blank?(row[:mac_address_pool])} }"
    end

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

    def ip_grant_steps(row, nic, target, pools)
      IP_GRANTS.filter_map do |pool_key, address_key|
        pool = pools[['Get-SCStaticIPAddressPool', row[pool_key].to_s.downcase]]
        next unless pool

        address = blank?(row[address_key]) ? '' : " -IPAddress #{quote(row[address_key])}"
        step('grant_ip_address', target,
             "$null = Grant-SCIPAddress -VMMServer $script:FogVmmServer -StaticIPAddressPool #{pool} " \
             "-GrantToObjectType VirtualNetworkAdapter -GrantToObjectID #{nic}.Id#{address}")
      end
    end

    def drive_step(row, storage_classification)
      disk = "$fogDisk#{row[:index]}"
      target = "disk #{row[:hard_disk_drive_id]}"
      case row[:action]
      when 'remove' then step('remove_disk', target, "$null = #{disk} | Remove-SCVirtualDiskDrive")
      when 'expand'
        step('expand_disk', target,
             "$null = Expand-SCVirtualDiskDrive -VirtualDiskDrive #{disk} -VirtualHardDiskSizeGB #{row[:size] / GIB}")
      else
        parts = Fog::Hyperv::Utils::Scvmm.scvmm_disk_drive_args(
          bus: row[:bus], lun: row[:lun], controller_type: row[:controller_type], path: row[:path],
          file_name: row[:file_name], size: row[:size], storage_classification: storage_classification,
          disk_type: row[:disk_type]
        )
        step('add_disk', "new disk #{row[:file_name]}",
             "$null = New-SCVirtualDiskDrive -VM $fogVM -VMMServer $script:FogVmmServer #{parts.join(' ')}")
      end
    end

    def scvmm_devices_answer
      <<~PS
        $fogOut = [PSCustomObject]@{
          steps = @($fogState.Steps); network_adapters = @($fogState.Written); completed = (-not $fogState.Failed)
        }
        Fog-ScvmmJson $fogOut
      PS
    end
  end
end
