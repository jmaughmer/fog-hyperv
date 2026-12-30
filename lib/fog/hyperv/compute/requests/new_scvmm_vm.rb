# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Creates a machine from a template or blank. Its adapters and disks belong to one
    # -JobGroup. The create runs asynchronously and answers at once; the caller waits for the
    # job. The script must not read the job itself: that ends the PowerShell process.
    # @return [Hash] vm (mapped row; :id falls back to the SCVMM ID while unplaced), job (Id alone or nil),
    #   completed (always false), existing_adapter_ids (the source's pre-create adapter ids)
    # rubocop:disable-next Metrics/ParameterLists -- one per setting
    def new_scvmm_vm(name:, vm_host: nil, path: nil, cloud: nil, host_group: nil,
                     vm_template: nil, hardware_profile: nil, guest_os_profile: nil, computer_name: nil,
                     generation: nil, secure_boot_template: nil, secure_boot_enabled: nil, tpm_enabled: nil,
                     description: nil, memory: nil, memory_minimum: nil, memory_maximum: nil,
                     dynamic_memory_enabled: nil, cpu_count: nil,
                     network_adapters: [], hard_drives: [], avoid_macs: [])
      intent = scvmm_create_intent(
        name: name, vm_host: vm_host, path: path, cloud: cloud, host_group: host_group,
        vm_template: vm_template, hardware_profile: hardware_profile,
        guest_os_profile: guest_os_profile, computer_name: computer_name, generation: generation,
        secure_boot_template: secure_boot_template, secure_boot_enabled: secure_boot_enabled,
        tpm_enabled: tpm_enabled, description: description, memory: memory, memory_minimum: memory_minimum,
        memory_maximum: memory_maximum, dynamic_memory_enabled: dynamic_memory_enabled, cpu_count: cpu_count,
        network_adapters: network_adapters, hard_drives: hard_drives, avoid_macs: avoid_macs
      )
      reply = run_scvmm_script(scvmm_create_body(intent))
      {
        vm: reply[:vm] && Fog::Hyperv::Utils::Scvmm.create_vm_row(reply[:vm]),
        job: reply[:job],
        completed: reply[:completed],
        existing_adapter_ids: Fog::Hyperv.wrap_rows(reply[:existing_adapter_ids]),
        chosen_macs: Fog::Hyperv.wrap_rows(reply[:chosen_macs]),
        placement_path: reply[:placement_path]
      }
    end

    private

    # Refuses missing or wrong values before any call. A template decides the kind of create;
    # without one the machine is blank.
    def scvmm_create_intent(**intent)
      raise ArgumentError, 'new_scvmm_vm requires a name' if intent[:name].to_s.strip.empty?

      intent[:set] = intent[:vm_template] ? :new_vm_from_template : :new_vm_from_hw_profile
      intent = Fog::Hyperv::Utils::ScvmmVmSettings.normalize(intent)
      intent[:network_adapters] = Array(intent[:network_adapters]).map do |nic|
        mac = nic[:mac_address].to_s.strip
        nic.merge(
          mac_address: mac.empty? ? nil : Fog::Hyperv::Utils::ScvmmMac.normalize_mac(mac, 'network adapter mac_address'),
          vlan_id: Fog::Hyperv::Utils::ScvmmMac.scvmm_vlan_id(nic[:vlan_id])
        )
      end
      intent[:hard_drives] = Array(intent[:hard_drives])
      intent[:avoid_macs] = Array(intent[:avoid_macs]).map do |mac|
        Fog::Hyperv::Utils::ScvmmMac.normalize_mac(mac, 'avoid_macs entry')
      end
      Fog::Hyperv::Utils::Scvmm.scvmm_validate_create_security!(intent)
      if intent[:set] != :new_vm_from_template &&
         (!intent[:guest_os_profile].to_s.strip.empty? || !intent[:computer_name].to_s.strip.empty?)
        raise ArgumentError, 'guest_os_profile and computer_name ride the template set only'
      end

      scvmm_require_placement!(intent)
      unless intent[:generation].nil? || Fog::Hyperv::Utils::Scvmm::GENERATION_SETS.include?(intent[:set])
        raise ArgumentError, "#{intent[:set]} takes no generation — a clone's generation comes from its template"
      end

      intent
    end

    # Placement resolves to host + path: the path is the caller's decision OR
    # auto-selected from the resolved host's volumes; a blank vm_host
    # needs a cloud or host group to rate.
    def scvmm_require_placement!(intent)
      return unless intent[:vm_host].to_s.strip.empty?
      return if intent[:cloud] || intent[:host_group]

      raise ArgumentError,
            "a #{intent[:set]} create with a blank vm_host requires a cloud or host_group to resolve the host"
    end

    # One shell: template + profile + guest-OS-profile resolution, the
    # duplicate guard, the rating pre-step, the auto-placement prelude, the
    # MAC machinery, the -JobGroup spine, the children, the create, answer.
    def scvmm_create_body(intent)
      scvmm = Fog::Hyperv::Utils::Scvmm
      children = scvmm_create_children(intent)
      settings = Fog::Hyperv::Utils::ScvmmVmSettings
      from_template = !intent[:vm_template].to_s.strip.empty?
      [
        scvmm_create_names_tpm?(intent) ? settings.refusal(settings.tpm_supported('New-SCVirtualMachine')) : '',
        scvmm.scvmm_template_resolution(intent),
        intent[:tpm_enabled] && from_template ? settings.refusal(settings.tpm_generation('$fogTemplate', 'template')) : '',
        scvmm.scvmm_guest_os_profile_resolution(intent),
        scvmm.scvmm_hardware_profile_resolution(intent[:hardware_profile]),
        scvmm_create_adapter_resolution(intent),
        scvmm.scvmm_duplicate_guard(intent),
        scvmm.scvmm_create_rating_prelude(intent),
        scvmm.scvmm_placement_prelude(intent),
        Fog::Hyperv::Utils::ScvmmMac.scvmm_mac_init_block(intent),
        children.empty? ? '' : "$fogJobGroup = [Guid]::NewGuid()\n#{children}",
        scvmm_create_call(intent, children: !children.empty?),
        scvmm.scvmm_create_answer(intent)
      ].reject { |part| part.to_s.strip.empty? }.join("\n")
    end

    # The finisher excludes these source adapters when it pairs the requested rows.
    # Capture them BEFORE New-SCVirtualMachine, inside the create's one shell.
    def scvmm_create_adapter_resolution(intent)
      lines = ['$fogExistingAdapterIds = @()']
      unless intent[:vm_template].to_s.strip.empty?
        lines << <<~PS
          $fogExistingAdapterIds += @(
            Get-SCVirtualNetworkAdapter -VMTemplate $fogTemplate -VMMServer $script:FogVmmServer |
              ForEach-Object { [string]$_.Id }
          )
        PS
      end
      unless intent[:hardware_profile].to_s.strip.empty?
        lines << <<~PS
          $fogExistingAdapterIds += @(
            Get-SCVirtualNetworkAdapter -HardwareProfile $fogHwProfile -VMMServer $script:FogVmmServer |
              ForEach-Object { [string]$_.Id }
          )
        PS
      end
      lines.join("\n")
    end

    # Turning the TPM off means something only for a clone: it may inherit one from its
    # template.
    def scvmm_create_names_tpm?(intent)
      intent[:tpm_enabled] || (intent[:tpm_enabled] == false && !intent[:vm_template].to_s.strip.empty?)
    end

    # The adapters and disks of the -JobGroup. Each call starts with $null = because any output
    # would break the JSON answer.
    def scvmm_create_children(intent)
      lines = []
      resolved_refs = {}
      intent[:network_adapters].each_with_index do |nic, index|
        resolutions = Fog::Hyperv::Utils::Scvmm.nic_object_resolutions(
          { vm_network: nic[:vm_network], vm_subnet: nic[:vm_subnet],
            logical_switch: nic[:logical_switch], port_classification: nic[:port_classification] },
          seen: resolved_refs
        )
        args = {}
        { VMNetwork: :vm_network, VMSubnet: :vm_subnet, LogicalSwitch: :logical_switch,
          PortClassification: :port_classification }.each do |parameter, key|
          next if nic[key].to_s.strip.empty?

          args[parameter] = Fog::Hyperv::Utils::Scvmm.nic_object_var(key, nic[key], resolved_refs)
        end
        args[:Synthetic] = true # a Generation-2 machine refuses the default NIC type
        mac_lines, mac_args = Fog::Hyperv::Utils::ScvmmMac.scvmm_nic_mac_vlan_args(nic, index: index, seed: intent[:name])
        lines.concat(mac_lines)
        args.merge!(mac_args)
        lines << resolutions unless resolutions.empty?
        lines << scvmm_child_call('New-SCVirtualNetworkAdapter',
                                  args.map { |key, value| value == true ? "-#{key}" : "-#{key} #{value}" })
      end
      lines.concat(scvmm_scsi_adapter_lines(intent))
      storage_class = nil
      intent[:hard_drives].each do |disk|
        # SCVMM accepts -StorageClassification only for a create from a template.
        classification = intent[:set] == :new_vm_from_template ? disk[:storage_classification] : nil
        if classification && classification != storage_class
          storage_class = classification
          lines << Fog::Hyperv::Utils::Scvmm.scvmm_storage_classification_resolution(classification)
        end
        parts = Fog::Hyperv::Utils::Scvmm.scvmm_disk_drive_args(
          bus: disk[:bus], lun: disk[:lun], controller_type: disk[:controller_type],
          path: disk[:path], file_name: disk[:file_name], size: disk[:size],
          storage_classification: classification, disk_type: disk[:disk_type],
          fallback_path: intent[:path].to_s.strip.empty? ? '$fogPath' : nil
        )
        lines << scvmm_child_call('New-SCVirtualDiskDrive', parts)
      end
      lines.reject { |line| line.to_s.strip.empty? }.join("\n")
    end

    # A bare VM needs its SCSI controllers composed before the disk children.
    def scvmm_scsi_adapter_lines(intent)
      return [] if intent[:set] == :new_vm_from_template

      buses = intent[:hard_drives].reject { |disk| disk[:controller_type].to_s.upcase == 'IDE' }
                                  .map { |disk| disk[:bus].to_i }
      return [] if buses.empty?

      Array.new(buses.max + 1) { scvmm_child_call('New-SCVirtualScsiAdapter', []) }
    end

    # The child's spine: the server, the JobGroup claim, and the child's own
    # parameters — one $null-suppressed line per child.
    def scvmm_child_call(cmdlet, parts)
      spine = ['-VMMServer $script:FogVmmServer', '-JobGroup $fogJobGroup']
      "$null = #{cmdlet} #{(spine + parts).join(' ')}"
    end

    # The -VMHost value: the rating-resolved host's Name when the pre-step
    # runs, the caller's quoted host otherwise.
    def scvmm_create_host_expression(intent)
      Fog::Hyperv::Utils::Scvmm.scvmm_create_rating?(intent) ? '$fogHost.Name' : scvmm_q(intent[:vm_host])
    end

    def scvmm_q(value)
      Fog::Hyperv::Utils::PsQuote.quote(value.to_s)
    end

    # The create: the set's parameters, the -JobGroup claim (children only),
    # and the async handoff. The fallback capture keeps the job only when the
    # variable never lands AND the value looks like a task or job.
    def scvmm_create_call(intent, children:)
      settings = Fog::Hyperv::Utils::ScvmmVmSettings
      args = { Name: scvmm_q(intent[:name]) }
      scvmm_create_source_args(intent, args)
      args[:VMMServer] = '$script:FogVmmServer'
      args[:JobGroup] = '$fogJobGroup' if children
      profile = intent[:hardware_profile].to_s
      args[:HardwareProfile] = '$fogHwProfile' unless profile.strip.empty?
      args[:SecureBootTemplate] = scvmm_q(intent[:secure_boot_template]) if intent[:secure_boot_template]
      args[:SecureBootEnabled] = settings.literal(intent[:secure_boot_enabled]) unless intent[:secure_boot_enabled].nil?
      args[:TPMEnabled] = settings.literal(intent[:tpm_enabled]) if scvmm_create_names_tpm?(intent)
      args[:Description] = scvmm_q(intent[:description]) if intent[:description]
      args[:MemoryMB] = intent[:memory] if intent[:memory]
      args[:GuestOSProfile] = '$fogGuestProfile' unless intent[:guest_os_profile].to_s.strip.empty?
      args[:ComputerName] = scvmm_q(intent[:computer_name]) if intent[:computer_name]
      args[:DynamicMemoryEnabled] = settings.literal(intent[:dynamic_memory_enabled]) unless intent[:dynamic_memory_enabled].nil?
      args.merge!(settings.memory_bounds(intent, :create))
      args[:CPUCount] = intent[:cpu_count] if intent[:cpu_count]
      args[:Generation] = intent[:generation] if intent[:generation]
      call = args.map { |key, value| "-#{key} #{value}" }.join(' ')
      <<~PS
        $fogJob = $null
        $fogCreated = New-SCVirtualMachine #{call} -RunAsynchronously -JobVariable 'fogJob'
        if ($null -eq $fogJob -and $null -ne $fogCreated -and ($fogCreated.PSObject.TypeNames -match 'Task|Job')) { $fogJob = $fogCreated }
      PS
    end

    def scvmm_create_source_args(intent, args)
      host = scvmm_create_host_expression(intent)
      args[:VMTemplate] = '$fogTemplate' if intent[:set] == :new_vm_from_template
      args[:VMHost] = host
      args[:Path] = intent[:path].to_s.strip.empty? ? '$fogPath' : scvmm_q(intent[:path])
    end
  end

  class Mock
    def new_scvmm_vm(**args)
      requires args, :name

      reply = handle_mock_response(_method: 'new_scvmm_vm')
      reply[:vm] = Fog::Hyperv::Utils::Scvmm.create_vm_row(reply[:vm]) if reply[:vm]
      reply
    end
  end
end
