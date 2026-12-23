# frozen_string_literal: true

require 'fog/hyperv/utils/ps_quote'

# The script parts of a create: the host rating, the template, the placement and the disks.
module Fog::Hyperv::Utils::Scvmm
  class << self
    # Picks a host when none is named: finds the hosts of the cloud or host group and lets
    # Get-SCVMHostRating rank them. The rating needs a template or a hardware profile, so a
    # create naming neither is refused.
    def scvmm_create_rating_prelude(intent)
      return '' unless scvmm_create_rating?(intent)

      scope = intent[:cloud] ? scvmm_cloud_scope(intent[:cloud]) : scvmm_host_group_scope(intent[:host_group])
      <<~PS
        #{scope}
        if ($fogCandidates.Count -eq 0) {
          Fog-ScvmmSentinel '#{NOT_FOUND}' 'no virtual machine host matches the placement scope'
          return
        }
        #{scvmm_rating_call(intent)}
        if ($null -eq $fogHost) {
          Fog-ScvmmSentinel '#{NOT_FOUND}' 'no host rated suitable for the placement scope'
          return
        }
      PS
    end

    def scvmm_create_rating?(intent)
      HOST_DEPLOYED_SETS.include?(intent[:set]) && intent[:vm_host].to_s.strip.empty?
    end

    def scvmm_cloud_scope(cloud)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(cloud.to_s)
      <<~PS
        $fogCloud = Get-SCCloud -VMMServer $script:FogVmmServer |
          Where-Object { $_.Name -eq #{quoted} -or $_.Id -eq #{quoted} } | Select-Object -First 1
        if ($null -eq $fogCloud) {
          Fog-ScvmmSentinel '#{NOT_FOUND}' 'no virtual machine host matches the placement scope'
          return
        }
        $fogCloudGroupIds = @($fogCloud.HostGroup | Where-Object { $null -ne $_ } | ForEach-Object { $_.Id })
        $fogCandidates = @(Get-SCVMHost -VMMServer $script:FogVmmServer |
          Where-Object { $null -ne $fogCloud -and $null -ne $_.Data -and $fogCloudGroupIds -contains $_.Data.HostGroupID })
      PS
    end

    def scvmm_host_group_scope(host_group)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(host_group.to_s)
      <<~PS
        $fogGroups = @(Get-SCVMHostGroup -VMMServer $script:FogVmmServer)
        $fogGroup = $fogGroups | Where-Object { $_.Name -eq #{quoted} -or $_.Id -eq #{quoted} } | Select-Object -First 1
        if ($null -eq $fogGroup) {
          Fog-ScvmmSentinel '#{NOT_FOUND}' 'no virtual machine host matches the placement scope'
          return
        }
        # The group and every group below it: the path of a nested group starts with the path of its parent.
        $fogTree = "$($fogGroup.Path)".ToLower() + '\\'
        $fogGroupIds = @($fogGroups | Where-Object {
          $_.Id -eq $fogGroup.Id -or ($fogGroup.Path -and "$($_.Path)".ToLower().StartsWith($fogTree))
        } | ForEach-Object { $_.Id })
        $fogCandidates = @(Get-SCVMHost -VMMServer $script:FogVmmServer |
          Where-Object { $null -ne $_.Data -and $fogGroupIds -contains $_.Data.HostGroupID })
      PS
    end

    # The rating is NewVMHostsTemplate over the scoped candidates, or
    # NewVMHosts over the hardware profile when the create names none.
    # Get-SCVMHostRating has no bare parameter set, so a create naming
    # neither takes the first scoped candidate instead of rating.
    def scvmm_rating_call(intent)
      source =
        if intent[:vm_template]
          '-VMTemplate $fogTemplate'
        elsif intent[:hardware_profile]
          '-HardwareProfile $fogHwProfile'
        end
      return "$fogHost = $fogCandidates | Select-Object -First 1" unless source

      <<~PS
        $fogHost = Get-SCVMHostRating -VMMServer $script:FogVmmServer -VMHost $fogCandidates #{source} -DiskSpaceGB #{scvmm_rating_disk_gb(intent)} -VMName #{Fog::Hyperv::Utils::PsQuote.quote(intent[:name].to_s)} |
          Where-Object { $_.Rating -gt 0 } |
          Sort-Object Rating -Descending |
          Select-Object -First 1
      PS
    end

    def scvmm_rating_disk_gb(intent)
      bytes = Array(intent[:hard_drives]).sum { |disk| whole_number(disk[:size], 'hard drive size').to_i }
      (bytes / 1_000_000_000.0).ceil.clamp(1, 65_535)
    end

    # The template resolves to its live object before the create composes.
    def scvmm_template_resolution(intent)
      return '' unless intent[:set] == :new_vm_from_template

      quoted = Fog::Hyperv::Utils::PsQuote.quote(intent[:vm_template])
      <<~PS
        $fogTemplate = Get-SCVMTemplate -VMMServer $script:FogVmmServer |
          Where-Object { $_.Name -eq #{quoted} -or $_.Id -eq #{quoted} } | Select-Object -First 1
        if ($null -eq $fogTemplate) {
          #{not_found_sentinel('virtual machine template', intent[:vm_template])}
          return
        }
      PS
    end

    # The duplicate-name guard: a name that already answers refuses the create
    # BEFORE any child or the VM itself composes — zero mutations, and a collision
    # can never bind the wrong existing machine downstream.
    def scvmm_duplicate_guard(intent)
      message = "a virtual machine named #{intent[:name]} already exists — the create refuses rather than risk binding the wrong machine"
      <<~PS
        $fogExisting = @(Get-SCVirtualMachine -VMMServer $script:FogVmmServer -Name #{Fog::Hyperv::Utils::PsQuote.quote(intent[:name])})
        if ($fogExisting.Count -gt 0) {
          Fog-ScvmmSentinel '#{REFUSED}' #{Fog::Hyperv::Utils::PsQuote.quote(message)}
          return
        }
      PS
    end

    # The guest OS profile resolves to its live object before the create
    # composes (the template set carries both parameters, measured); the
    # computer name rides as a quoted literal beside it.
    def scvmm_guest_os_profile_resolution(intent)
      return '' if intent[:guest_os_profile].to_s.strip.empty?

      quoted = Fog::Hyperv::Utils::PsQuote.quote(intent[:guest_os_profile])
      <<~PS
        $fogGuestProfile = Get-SCGuestOSProfile -VMMServer $script:FogVmmServer |
          Where-Object { $_.Name -eq #{quoted} -or $_.Id -eq #{quoted} } | Select-Object -First 1
        if ($null -eq $fogGuestProfile) {
          #{not_found_sentinel('guest OS profile', intent[:guest_os_profile])}
          return
        }
      PS
    end

    # Picks the path when none is named: the cluster shared volume with the most free space that
    # fits, else the first host path that fits, else a refusal that states the size. The disks
    # of a template are not counted.
    def scvmm_placement_prelude(intent)
      return '' unless intent[:path].to_s.strip.empty?

      <<~PS
        #{scvmm_placement_target(intent)}
        $fogNeed = [uint64]#{scvmm_placement_need(intent)}
        $fogPath = $null
        if ($null -ne $fogTarget.HostCluster) {
          $fogCsv = @($fogTarget.HostCluster.SharedVolumes |
            Where-Object { $null -ne $_ -and $_.FreeSpace -ge $fogNeed } |
            Sort-Object FreeSpace -Descending | Select-Object -First 1)
          if ($fogCsv.Count -gt 0) { $fogPath = $fogCsv[0].Name }
        }
        if ($null -eq $fogPath) {
          foreach ($fogVmPath in @($fogTarget.VMPaths)) {
            $fogBacking = @(
              $fogTarget.DiskVolumes |
                Where-Object { $null -ne $_ -and ($_.Name -eq $fogVmPath -or $fogVmPath.ToLower().StartsWith($_.Name.ToLower())) } |
                Sort-Object { $_.Name.Length } -Descending | Select-Object -First 1
            )
            if ($fogBacking.Count -gt 0 -and $fogBacking[0].FreeSpace -ge $fogNeed) { $fogPath = $fogVmPath; break }
          }
        }
        if ($null -eq $fogPath) {
          $fogLargest = @($fogTarget.DiskVolumes | Where-Object { $null -ne $_ } |
            Sort-Object FreeSpace -Descending | Select-Object -First 1)
          $fogLargestFree = if ($fogLargest.Count -gt 0) { $fogLargest[0].FreeSpace } else { 0 }
          Fog-ScvmmSentinel '#{REFUSED}' "no volume on host $($fogTarget.Name) fits the create — needed $fogNeed bytes, the largest free volume holds $fogLargestFree"
          return
        }
      PS
    end

    # The placement target: the rating's VMHost when the pre-step ran, the
    # resolved live host otherwise. A miss names the host and emits the
    # sentinel before the create composes.
    def scvmm_placement_target(intent)
      if scvmm_create_rating?(intent)
        # A rated $fogHost carries its VMHost; the unrated fallback IS one.
        host_read = intent[:vm_template] || intent[:hardware_profile] ? '$fogHost.VMHost' : '$fogHost'
        <<~PS
          $fogTarget = #{host_read}
          if ($null -eq $fogTarget) {
            #{not_found_sentinel('virtual machine host', intent[:name])}
            return
          }
        PS
      else
        quoted = Fog::Hyperv::Utils::PsQuote.quote(intent[:vm_host])
        <<~PS
          $fogTarget = Get-SCVMHost -VMMServer $script:FogVmmServer |
            Where-Object { $_.Name -eq #{quoted} -or $_.ComputerName -eq #{quoted} -or $_.FQDN -eq #{quoted} } | Select-Object -First 1
          if ($null -eq $fogTarget) {
            #{not_found_sentinel('virtual machine host', intent[:vm_host])}
            return
          }
        PS
      end
    end

    # The placement need: the requested disk bytes plus the startup memory —
    # both validated pre-wire, the sum a volume must hold.
    def scvmm_placement_need(intent)
      disks = Array(intent[:hard_drives]).sum { |disk| disk[:size].to_i }
      disks + (intent[:memory].to_i * 1_048_576)
    end

    # The shared new-disk composition. Every new-disk parameter set REQUIRES
    # bus, lun, the controller switch, the disk-type switch, and the size in
    # MB. The controller defaults to SCSI and the disk type to -Dynamic.
    # rubocop:disable-next Metrics/ParameterLists -- the wire contract names every parameter
    def scvmm_disk_drive_args(bus:, lun:, controller_type:, path:, file_name:, size:,
                              storage_classification: nil, fallback_path: nil, disk_type: nil)
      scsi = disk_controller!(controller_type)
      parts = ["-Bus #{disk_axis!(bus, 'bus', 0..3)}", "-LUN #{disk_axis!(lun, 'lun', scsi ? (0..63) : (0..1))}"]
      parts << (scsi ? '-SCSI' : '-IDE')
      parts << disk_type_switch!(disk_type)
      parts << "-VirtualHardDiskSizeMB #{disk_size_mb!(size)}"
      parts << "-FileName #{Fog::Hyperv::Utils::PsQuote.quote(disk_file_name!(file_name))}"
      if path.to_s.strip.empty?
        parts << "-Path #{fallback_path}" unless fallback_path.to_s.strip.empty?
      else
        parts << "-Path #{Fog::Hyperv::Utils::PsQuote.quote(path.to_s)}"
      end
      parts << '-StorageClassification $fogStorageClass' unless storage_classification.to_s.strip.empty?
      parts
    end

    def disk_type_switch!(disk_type)
      name = disk_type.to_s.strip
      return '-Dynamic' if name.empty? || name.casecmp('dynamic').zero?
      return '-Fixed' if name.casecmp('fixed').zero?

      raise ArgumentError, "disk_type must be 'Dynamic' or 'Fixed', not #{disk_type.inspect}"
    end

    def disk_controller!(controller_type)
      name = controller_type.to_s.strip
      return true if name.empty? || name.casecmp('scsi').zero?
      return false if name.casecmp('ide').zero?

      raise ArgumentError, "controller_type must be 'SCSI' or 'IDE', not #{controller_type.inspect}"
    end

    def disk_axis!(value, option, range)
      number = whole_number(value, option)
      unless number && range.cover?(number)
        raise ArgumentError, "#{option} must be between #{range.first} and #{range.last}, not #{value.inspect}"
      end

      number
    end

    def disk_size_mb!(size)
      bytes = whole_number(size, 'size')
      raise ArgumentError, 'size must be a whole number of bytes' if bytes.nil? || bytes <= 0
      raise ArgumentError, "size must be divisible by 1 MiB, not #{size.inspect}" unless (bytes % 1_048_576).zero?

      bytes / 1_048_576
    end

    def disk_file_name!(file_name)
      name = file_name.to_s.strip
      raise ArgumentError, 'file_name is required for a new disk' if name.empty?

      # A name without a disk extension rides the .vhdx append (the contract's
      # derive rule); an existing .vhdx/.vhd extension rides verbatim.
      name.match?(/\.(vhdx|vhd)\z/i) ? name : "#{name}.vhdx"
    end
  end
end
