# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The compound create is ONE surface the probe gates: the intent
    # branching, the set precedence, the JobGroup children, and the poll
    # handoff all read against one another — splitting them across files
    # would separate the contract from its only caller.
    # rubocop:disable Metrics/ClassLength

    # The compound create the probe gates. The eleven parameter sets branch to
    # the sets that matter to Foreman: a template clone carries all four of
    # -Name/-VMTemplate/-VMHost/-Path, host-deployed sets mandatory
    # -VMHost/-Path, library-stored rides -LibraryServer/-SharePath. The
    # children compose under ONE -JobGroup GUID just before the VM; the create
    # rides -RunAsynchronously -JobVariable; the sync poll is bounded — an
    # unfinished job answers completed:false with its row, the ScvmmJobWait
    # handoff. A blank vm_host under a named cloud/host group runs the
    # Get-SCVMHostRating pre-step that resolves the host first.
    # @return [Hash] vm (the mapped row, nil while unplaced), job (nil when
    #   the seam never captured one), completed (a terminal job state reached)
    # rubocop:disable Metrics/ParameterLists,Naming/MethodParameterName -- the wire contract names every parameter
    def new_scvmm_vm(name:, vm_host: nil, path: nil, cloud: nil, host_group: nil,
                     vm_template: nil, vm: nil, virtual_hard_disk: nil, vm_configuration: nil,
                     library_server: nil, share_path: nil, hardware_profile: nil,
                     generation: nil, secure_boot_template: nil, description: nil,
                     memory: nil, cpu_count: nil, network_adapters: [], hard_drives: [],
                     dvd_drives: [], job_timeout: 45)
      intent = scvmm_create_intent(
        name: name, vm_host: vm_host, path: path, cloud: cloud, host_group: host_group,
        vm_template: vm_template, vm: vm, virtual_hard_disk: virtual_hard_disk,
        vm_configuration: vm_configuration, library_server: library_server,
        share_path: share_path, hardware_profile: hardware_profile, generation: generation,
        secure_boot_template: secure_boot_template, description: description,
        memory: memory, cpu_count: cpu_count, network_adapters: network_adapters,
        hard_drives: hard_drives, dvd_drives: dvd_drives
      )
      intent[:job_timeout] = scvmm_job_timeout(job_timeout)
      reply = run_scvmm_script(scvmm_create_body(intent))
      {
        vm: reply[:vm] && Fog::Hyperv::Utils::Scvmm.vm_row(reply[:vm]),
        job: reply[:job],
        completed: reply[:completed]
      }
    end

    # The sets that place the machine on a host: the rating pre-step applies
    # to these, and only these compose -JobGroup children (the children's
    # composition set is the VMHost set).
    HOST_DEPLOYED_SETS = %i[new_vm_from_template new_vm_from_vm
                            new_vm_from_virtual_disk new_vm_from_hw_profile].freeze
    # A clone's generation comes from its template/source — -Generation rides
    # the blank and stored sets only.
    GENERATION_SETS = %i[new_vm_from_hw_profile new_stored_vm_from_vm
                         new_stored_vm_from_virtual_disk new_stored_vm_from_hardware_profile].freeze

    private

    # Fail-closed branching: the missing parameter is named before any wire
    # traffic (refuse-don't-repair), and an ambiguous source resolves by the
    # documented precedence — library, template, cloud, VM, VHD, config, blank.
    def scvmm_create_intent(**intent)
      raise ArgumentError, 'new_scvmm_vm requires a name' if intent[:name].to_s.strip.empty?

      intent[:set] = scvmm_create_set(intent)
      intent[:generation] = Fog::Hyperv::Utils::Scvmm.whole_number(intent[:generation], 'generation')
      intent[:memory] = Fog::Hyperv::Utils::Scvmm.whole_number(intent[:memory], 'memory')
      intent[:cpu_count] = Fog::Hyperv::Utils::Scvmm.whole_number(intent[:cpu_count], 'cpu_count')
      scvmm_create_set_guards!(intent)
      intent[:network_adapters] = Array(intent[:network_adapters])
      intent[:hard_drives] = Array(intent[:hard_drives])
      intent[:dvd_drives] = Array(intent[:dvd_drives])
      intent
    end

    def scvmm_create_set(intent)
      return scvmm_stored_set(intent) if intent[:library_server] || intent[:share_path]
      return :new_vm_from_template if intent[:vm_template]
      return :new_vm_from_vm_cloud if intent[:vm] && intent[:cloud]
      return :new_vm_from_vm if intent[:vm]
      return :new_vm_from_virtual_disk if intent[:virtual_hard_disk]
      return :new_vm_from_vm_config if intent[:vm_configuration]

      :new_vm_from_hw_profile
    end

    def scvmm_stored_set(intent)
      unless intent[:library_server] && intent[:share_path]
        raise ArgumentError, 'a library-stored create requires both library_server and share_path'
      end
      return :new_stored_vm_from_vm if intent[:vm]
      return :new_stored_vm_from_virtual_disk if intent[:virtual_hard_disk]
      return :new_stored_vm_from_hardware_profile if intent[:hardware_profile]

      raise ArgumentError, 'a library-stored create requires a source: vm, virtual_hard_disk, or hardware_profile'
    end

    def scvmm_create_set_guards!(intent)
      set = intent[:set]
      scvmm_require_placement!(intent, set) if HOST_DEPLOYED_SETS.include?(set)
      scvmm_require_child_host!(intent, set)
      return if intent[:generation].nil? || GENERATION_SETS.include?(set)

      raise ArgumentError, "#{set} takes no generation — a clone's generation comes from its template or source"
    end

    # Placement always resolves to host + path: a named host carries it, a
    # blank host under a named cloud/host group rides the rating pre-step, and
    # the path is the caller's placement decision, never inferred.
    def scvmm_require_placement!(intent, set)
      raise ArgumentError, "a #{set} create requires a path" if intent[:path].to_s.strip.empty?
      return unless intent[:vm_host].to_s.strip.empty?
      return if intent[:cloud] || intent[:host_group]

      raise ArgumentError,
            "a #{set} create with a blank vm_host requires a cloud or host_group to resolve the host"
    end

    # The children's composition set is the VMHost set: a stored, cloud, or
    # config create has no host to compose them into, so the intent is refused
    # naming the requests that add them after the create.
    def scvmm_require_child_host!(intent, set)
      children = intent[:network_adapters].any? || intent[:hard_drives].any? || intent[:dvd_drives].any? ||
                 intent[:hardware_profile].is_a?(Hash)
      return if HOST_DEPLOYED_SETS.include?(set) || !children

      raise ArgumentError, "#{set} composes no -JobGroup children; add them after the create with " \
                           'the NIC and disk requests'
    end

    # The bounded window: a whole number of seconds, refused verbatim when it
    # is not one — the poll deadline IS the ScvmmJobWait handoff boundary.
    def scvmm_job_timeout(job_timeout)
      seconds =
        case job_timeout
        when String then Integer(job_timeout, 10)
        when Integer then job_timeout
        else raise TypeError, 'not a whole number'
        end
      raise ArgumentError, "job_timeout must be positive, not #{job_timeout.inspect}" unless seconds.positive?

      seconds
    rescue ArgumentError, TypeError
      raise ArgumentError, "job_timeout must be a whole number of seconds, not #{job_timeout.inspect}"
    end

    def scvmm_integer(value, option)
      Fog::Hyperv::Utils::Scvmm.whole_number(value, option)
    end

    # One shell: template resolution, rating pre-step, -JobGroup spine, children, create, poll, answer.
    def scvmm_create_body(intent)
      [
        scvmm_create_template_resolution(intent),
        scvmm_create_rating_prelude(intent),
        '$fogJobGroup = [Guid]::NewGuid()',
        scvmm_create_children(intent),
        scvmm_create_call(intent),
        scvmm_create_poll(intent),
        scvmm_create_answer(intent)
      ].reject { |part| part.to_s.strip.empty? }.join("\n")
    end

    # The -VMTemplate converter refuses a raw GUID and resolves the NAME, so the
    # template resolves through Get-SCVMTemplate (name-or-GUID → Template object)
    # before composing; the rating and the create ride the SAME object.
    def scvmm_create_template_resolution(intent)
      return '' unless intent[:set] == :new_vm_from_template

      quoted = scvmm_q(intent[:vm_template])
      <<~PS
        $fogTemplate = @(Get-SCVMTemplate -VMMServer $script:FogVmmServer |
          Where-Object { $_.Name -eq #{quoted} -or $_.Id -eq #{quoted} }) | Select-Object -First 1
        if ($null -eq $fogTemplate) {
          Fog-ScvmmSentinel '#{Fog::Hyperv::Utils::Scvmm::NOT_FOUND}' 'no virtual machine template matches the name or id given'
          return
        }
      PS
    end

    # The blank-host pre-step: the scope resolves candidates by the LIVE identity
    # shape and Get-SCVMHostRating ranks them. No bare rating set exists — the
    # template rating is NewVMHostsTemplate; a no-template source is refused.
    def scvmm_create_rating_prelude(intent)
      return '' unless scvmm_create_rating?(intent)

      scope = intent[:cloud] ? scvmm_cloud_scope(intent[:cloud]) : scvmm_host_group_scope(intent[:host_group])
      <<~PS
        #{scope}
        if ($fogCandidates.Count -eq 0) {
          Fog-ScvmmSentinel '#{Fog::Hyperv::Utils::Scvmm::NOT_FOUND}' 'no virtual machine host matches the placement scope'
          return
        }
        #{scvmm_rating_call(intent)}
        if ($null -eq $fogHost) {
          Fog-ScvmmSentinel '#{Fog::Hyperv::Utils::Scvmm::NOT_FOUND}' 'no host rated suitable for the placement scope'
          return
        }
      PS
    end

    def scvmm_create_rating?(intent)
      HOST_DEPLOYED_SETS.include?(intent[:set]) && intent[:vm_host].to_s.strip.empty?
    end

    # The scopes ride the LIVE identity shape: cloud .HostGroup (a list) vs host
    # Data.HostGroupID — no HostGroupIds/HostGroupId properties exist.
    def scvmm_cloud_scope(cloud)
      quoted = scvmm_q(cloud)
      <<~PS
        $fogCloud = Get-SCCloud -VMMServer $script:FogVmmServer |
          Where-Object { $_.Name -eq #{quoted} -or $_.Id -eq #{quoted} } | Select-Object -First 1
        $fogCloudGroupIds = @($fogCloud.HostGroup | Where-Object { $null -ne $_ } | ForEach-Object { $_.Id })
        $fogCandidates = @(Get-SCVMHost -VMMServer $script:FogVmmServer |
          Where-Object { $null -ne $fogCloud -and $null -ne $_.Data -and $fogCloudGroupIds -contains $_.Data.HostGroupID })
      PS
    end

    def scvmm_host_group_scope(host_group)
      quoted = scvmm_q(host_group)
      <<~PS
        $fogGroup = Get-SCVMHostGroup -VMMServer $script:FogVmmServer |
          Where-Object { $_.Name -eq #{quoted} -or $_.Id -eq #{quoted} } | Select-Object -First 1
        $fogCandidates = @(Get-SCVMHost -VMMServer $script:FogVmmServer |
          Where-Object { $null -ne $fogGroup -and $null -ne $_.Data -and $_.Data.HostGroupID -eq $fogGroup.Id })
      PS
    end

    # The template rating is NewVMHostsTemplate over the scoped candidates, ranked and topped.
    def scvmm_rating_call(intent)
      return scvmm_rating_refusal unless intent[:vm_template]

      <<~PS
        $fogHost = @(Get-SCVMHostRating -VMMServer $script:FogVmmServer -VMHost $fogCandidates -VMTemplate $fogTemplate -DiskSpaceGB #{scvmm_rating_disk_gb(intent)} -VMName #{scvmm_q(intent[:name])}) |
          Sort-Object Rating -Descending |
          Select-Object -First 1
      PS
    end

    def scvmm_rating_refusal
      <<~PS
        Fog-ScvmmSentinel '#{Fog::Hyperv::Utils::Scvmm::REFUSED}' 'host rating requires a template source: Get-SCVMHostRating has no bare parameter set on this surface'
        return
      PS
    end

    def scvmm_rating_disk_gb(intent)
      bytes = Array(intent[:hard_drives]).sum { |disk| Fog::Hyperv::Utils::Scvmm.whole_number(disk[:size], 'hard drive size').to_i }
      (bytes / 1_000_000_000.0).ceil.clamp(1, 65_535)
    end

    # Every child rides the VMHost composition set: the -VMMServer/-VMHost/
    # -JobGroup spine plus the intent's own named parameters, all under the
    # ONE GUID the VM create then claims.
    def scvmm_create_children(intent)
      lines = []
      host = scvmm_create_host_expression(intent)
      intent[:network_adapters].each do |nic|
        args = {}
        args[:VMNetwork] = nic[:vm_network] && scvmm_q(nic[:vm_network])
        args[:VMSubnet] = nic[:vm_subnet] && scvmm_q(nic[:vm_subnet])
        args[:LogicalSwitch] = nic[:logical_switch] && scvmm_q(nic[:logical_switch])
        args[:PortClassification] = nic[:port_classification] && scvmm_q(nic[:port_classification])
        args[:IPv4AddressPool] = nic[:ipv4_address_pool] && scvmm_q(nic[:ipv4_address_pool])
        args[:IPv6AddressPool] = nic[:ipv6_address_pool] && scvmm_q(nic[:ipv6_address_pool])
        lines << scvmm_child_call('New-SCVirtualNetworkAdapter', host: host, args: args.compact)
      end
      intent[:dvd_drives].each do |dvd|
        args = { Path: dvd[:path] && scvmm_q(dvd[:path]) }.compact
        lines << scvmm_child_call('New-SCVirtualDVDDrive', host: host, args: args)
      end
      intent[:hard_drives].each do |disk|
        args = { Path: disk[:path] && scvmm_q(disk[:path]) }
        args[:Size] = scvmm_integer(disk[:size], 'hard drive size') if disk[:size]
        lines << scvmm_child_call('New-SCVirtualDiskDrive', host: host, args: args.compact)
      end
      profile = intent[:hardware_profile]
      if profile.is_a?(Hash)
        args = { Name: scvmm_q(profile[:name]) }
        args[:Generation] = scvmm_integer(profile[:generation], 'hardware profile generation') if profile[:generation]
        lines << scvmm_child_call('New-SCHardwareProfile', host: host, args: args)
      end
      lines.join("\n")
    end

    def scvmm_child_call(cmdlet, host:, args:)
      parts = ['-VMMServer $script:FogVmmServer', "-VMHost #{host}", '-JobGroup $fogJobGroup']
      parts.concat(args.map { |key, value| "-#{key} #{value}" })
      "#{cmdlet} #{parts.join(' ')}"
    end

    # The -VMHost value: the rating-resolved host's Name when the pre-step
    # runs, the caller's quoted host otherwise.
    def scvmm_create_host_expression(intent)
      scvmm_create_rating?(intent) ? '$fogHost.Name' : scvmm_q(intent[:vm_host])
    end

    def scvmm_q(value)
      Fog::Hyperv::Utils::PsQuote.quote(value.to_s)
    end

    # The create: the set's mandatory + optional parameters, the -JobGroup
    # claim, and the async handoff (-RunAsynchronously -JobVariable). The
    # fallback capture keeps the job in hand when the variable never lands.
    def scvmm_create_call(intent)
      args = { Name: scvmm_q(intent[:name]) }
      scvmm_create_source_args(intent, args)
      args[:VMMServer] = '$script:FogVmmServer'
      args[:JobGroup] = '$fogJobGroup'
      profile = intent[:hardware_profile]
      profile = profile[:name] if profile.is_a?(Hash)
      args[:HardwareProfile] = scvmm_q(profile) if profile
      args[:SecureBootTemplate] = scvmm_q(intent[:secure_boot_template]) if intent[:secure_boot_template]
      args[:Description] = scvmm_q(intent[:description]) if intent[:description]
      args[:MemoryMB] = intent[:memory] if intent[:memory]
      args[:CPUCount] = intent[:cpu_count] if intent[:cpu_count]
      args[:Generation] = intent[:generation] if intent[:generation]
      call = args.map { |key, value| "-#{key} #{value}" }.join(' ')
      <<~PS
        $fogJob = $null
        $fogCreated = New-SCVirtualMachine #{call} -RunAsynchronously -JobVariable 'fogJob'
        if ($null -eq $fogJob -and $null -ne $fogCreated) { $fogJob = $fogCreated }
      PS
    end

    def scvmm_create_source_args(intent, args)
      host = scvmm_create_host_expression(intent)
      case intent[:set]
      when :new_vm_from_template
        args[:VMTemplate] = '$fogTemplate'
        args[:VMHost] = host
        args[:Path] = scvmm_q(intent[:path])
      when :new_vm_from_vm_cloud
        args[:VM] = scvmm_q(intent[:vm])
        args[:Cloud] = scvmm_q(intent[:cloud])
      when :new_vm_from_vm
        args[:VM] = scvmm_q(intent[:vm])
        args[:VMHost] = host
        args[:Path] = scvmm_q(intent[:path])
      when :new_vm_from_virtual_disk
        args[:VirtualHardDisk] = scvmm_q(intent[:virtual_hard_disk])
        args[:VMHost] = host
        args[:Path] = scvmm_q(intent[:path])
      when :new_vm_from_vm_config
        args[:VMConfiguration] = scvmm_q(intent[:vm_configuration])
        args[:Cloud] = scvmm_q(intent[:cloud]) if intent[:cloud]
      when :new_stored_vm_from_vm
        args[:VM] = scvmm_q(intent[:vm])
        args[:LibraryServer] = scvmm_q(intent[:library_server])
        args[:SharePath] = scvmm_q(intent[:share_path])
      when :new_stored_vm_from_virtual_disk
        args[:VirtualHardDisk] = scvmm_q(intent[:virtual_hard_disk])
        args[:LibraryServer] = scvmm_q(intent[:library_server])
        args[:SharePath] = scvmm_q(intent[:share_path])
      when :new_stored_vm_from_hardware_profile
        profile = intent[:hardware_profile]
        args[:HardwareProfile] = scvmm_q(profile[:name]) if profile.is_a?(Hash)
        args[:LibraryServer] = scvmm_q(intent[:library_server])
        args[:SharePath] = scvmm_q(intent[:share_path])
      else
        args[:VMHost] = host
        args[:Path] = scvmm_q(intent[:path])
      end
    end

    # The bounded sync window: poll the job's own status server-side (the
    # refreshed job row, never the shell), break at the deadline, and mark
    # completion only on a terminal state — a still-running job at the
    # deadline answers completed:false for the plugin's handoff. The deadline
    # comparison rides a variable, never a parenthesised condition: the
    # if-condition scanner reads a closing paren as the condition's end. A failed
    # re-read is "still running": one transient early-window TaskUIState read must
    # not abort a progressing create (the plugin's job-wait rescue, mirrored).
    def scvmm_create_poll(intent)
      <<~PS
        $fogDeadline = (Get-Date).AddSeconds(#{intent[:job_timeout]})
        while ($null -ne $fogJob) {
          break if $fogJob.Status -match 'Completed|Failed|Cancelled'
          $fogNow = Get-Date
          break if $fogNow -ge $fogDeadline
          Start-Sleep -Milliseconds 500
          try {
            $fogRead = Get-SCJob -Id $fogJob.Id -VMMServer $script:FogVmmServer -ErrorAction Stop
            if ($null -ne $fogRead) { $fogJob = $fogRead }
          } catch {
            # A transient read failure keeps the last known row and polls on.
          }
        }
        $fogCompleted = $null -ne $fogJob -and $fogJob.Status -match 'Completed|Failed|Cancelled'
      PS
    end

    # The final read: the created machine by name — the host-deployed sets
    # have materialized its VMId by now; a stored machine still unplaced
    # answers its row with a null VMId (the D3 async window).
    def scvmm_create_answer(intent)
      <<~PS
        $fogVM = @(Get-SCVirtualMachine -VMMServer $script:FogVmmServer |
          Where-Object { $_.Name -eq #{scvmm_q(intent[:name])} }) | Select-Object -First 1
        $fogOut = [PSCustomObject]@{
          vm = $(if ($fogVM) { $fogVM | Select-Object #{Fog::Hyperv::Utils::Scvmm::SCVMM_VM_FIELDS} } else { $null })
          job = $(if ($fogJob) { $fogJob | Select-Object Id, Name, Status } else { $null })
          completed = $fogCompleted
        }
        Fog-ScvmmJson $fogOut
      PS
    end
    # rubocop:enable Metrics/ParameterLists,Naming/MethodParameterName
    # rubocop:enable Metrics/ClassLength
  end

  class Mock
    # The fixture answers the same {vm, job, completed} shape with the mapped
    # VM row — the create path reads it with no machine behind the client.
    def new_scvmm_vm(**_args)
      reply = handle_mock_response(_method: 'new_scvmm_vm')
      reply[:vm] = Fog::Hyperv::Utils::Scvmm.vm_row(reply[:vm]) if reply[:vm]
      reply
    end
  end
end
