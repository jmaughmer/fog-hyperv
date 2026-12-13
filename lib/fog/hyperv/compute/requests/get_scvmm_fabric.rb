# frozen_string_literal: true

class Fog::Hyperv::Compute
  # The fabric read's own composition: the section tables and the body
  # builders. utils/scvmm.rb owns the transport seam (preamble, sentinels,
  # decode); this file owns WHAT the batched read asks the VMM server for.
  #
  # The cmdlet each list section reads; server, clusters, hosts, clouds, and
  # csvs compose from the cached server connection and the clusters' reads instead.
  SCVMM_SECTION_CMDLETS = {
    host_groups: 'Get-SCVMHostGroup',
    storage_classifications: 'Get-SCStorageClassification',
    vm_networks: 'Get-SCVMNetwork', vm_subnets: 'Get-SCVMSubnet',
    logical_switches: 'Get-SCLogicalSwitch', port_classifications: 'Get-SCPortClassification',
    mac_pools: 'Get-SCMACAddressPool', ip_pools: 'Get-SCStaticIPAddressPool',
    vm_templates: 'Get-SCVMTemplate', hardware_profiles: 'Get-SCHardwareProfile',
    guest_os_profiles: 'Get-SCGuestOSProfile'
  }.freeze

  # The projected fields per section; a name the object lacks degrades to null.
  # hosts/clouds ride the measured 7.2b live shape (Data.HostClusterID/
  # Data.HostGroupID, cloud .HostGroup) as calculated properties; the confirmed
  # always-null phantom fields are DROPPED — nulls the cache would serve as real.
  # The enum fields ride [string]-cast computeds; ip_pools the canonical is_ipv6;
  # vm_templates' OS rides as a name STRING; logical_switches has no HostIds.
  SCVMM_SECTION_FIELDS = {
    clusters: %w[Id Name Description Status],
    hosts: %w[Id Name ComputerName Fqdn Status],
    host_groups: %w[Id Name Description Path],
    clouds: %w[Id Name Description],
    storage_classifications: %w[Id Name Description],
    vm_networks: %w[Id Name Description LogicalNetworkId LogicalNetworkName],
    vm_subnets: %w[Id Name VmNetworkId Subnet SubnetVlans SupportsDhcp LogicalNetworkDefinitionId],
    logical_switches: %w[Id Name Description EnableSriov],
    port_classifications: %w[Id Name Description],
    mac_pools: %w[Id Name MacAddressRangeStart MacAddressRangeEnd AvailableAddresses],
    ip_pools: %w[Id Name Subnet IpAddressRangeStart IpAddressRangeEnd AvailableAddresses VlanId VmSubnetId],
    vm_templates: %w[Id Name Description Generation CPUCount DynamicMemoryEnabled IsHighlyAvailable],
    hardware_profiles: %w[Id Name Description Generation CPUCount DynamicMemoryEnabled
                          DynamicMemoryMinimumMB DynamicMemoryMaximumMB IsHighlyAvailable
                          SecureBootEnabled TpmEnabled],
    # The OS name and nothing else — never passwords, keys, or answer files.
    guest_os_profiles: %w[Id Name]
  }.freeze

  # The computed projections sections append to their bare-field reads: the
  # [string]-cast enums, canonical is_ipv6, the pool's HostGroups join, and
  # the template's OperatingSystem as its name.
  SCVMM_SECTION_COMPUTED = {
    clusters: "@{n='VirtualizationPlatform';e={[string]$_.VirtualizationPlatform}}",
    vm_networks: "@{n='IsolationType';e={[string]$_.IsolationType}}",
    ip_pools: "@{n='is_ipv6';e={$_.IsIPv6}}",
    vm_templates: "@{n='OperatingSystem';e={$_.OperatingSystem.Name}}",
    guest_os_profiles: "@{n='OperatingSystem';e={$_.OperatingSystem.Name}}",
    mac_pools: "@{n='HostGroupIds';e={@($_.HostGroups | Where-Object { $null -ne $_ } | " \
               'ForEach-Object { [string]$_.Id })}}'
  }.freeze

  class Real
    # The batched fabric read: ONE shell for the whole contract fabric. The
    # optional sections filter runs ONLY the named readers (clusters and csvs
    # share ONE Get-SCVMHostCluster read); the warm-cache budget (0 shells) is
    # the plugin's fabric cache, not this read.
    # @param sections [Array<Symbol>,nil] the sections to read; nil names all
    # @return [Hash] the decoded, uncamelized fabric, keyed by section
    def get_scvmm_fabric(sections: nil)
      names = Fog::Hyperv::Utils::Scvmm.section_names(sections)
      body = scvmm_fabric_body(names)
      Fog::Hyperv::Utils::Scvmm.slice_fabric(run_scvmm_script(body, retryable: true), names)
    end

    private

    # One shell, every named section in contract order, each list section one
    # projected read. clusters and csvs share ONE Get-SCVMHostCluster read —
    # the csvs section flattens that read's SharedVolumes, so the Phase 5
    # storage roots cost no extra wire.
    def scvmm_fabric_body(names)
      lines = ['$fogSections = [ordered]@{}']
      lines << '$fogClusters = @(Get-SCVMHostCluster -VMMServer $script:FogVmmServer)' \
        if names.include?(:clusters) || names.include?(:csvs)
      Fog::Hyperv::Utils::Scvmm::SECTIONS.each do |name|
        next unless names.include?(name)

        lines << scvmm_fabric_section_line(name)
      end
      lines << 'Fog-ScvmmJson $fogSections'
      lines.join("\n")
    end

    def scvmm_fabric_section_line(name)
      case name
      when :server
        "$fogSections['server'] = [PSCustomObject]@{ name = $script:FogVmmServer.Name; " \
        'product_version = $script:FogVmmServer.ProductVersion; ' \
        "fqdn = #{Fog::Hyperv::Utils::PsQuote.quote(hyperv_scvmm_server)} }"
      when :clusters
        "$fogSections['clusters'] = @($fogClusters | Select-Object " \
        "#{SCVMM_SECTION_FIELDS[:clusters].join(', ')}, #{SCVMM_SECTION_COMPUTED[:clusters]})"
      when :hosts
        # [string] casts are load-bearing: an uncast [Guid] objectifies in computed properties.
        <<~PS
          $fogSections['hosts'] = @(Get-SCVMHost -VMMServer $script:FogVmmServer |
            Select-Object #{SCVMM_SECTION_FIELDS[:hosts].join(', ')},
              @{n='HostClusterId';e={[string]$_.Data.HostClusterID}},
              @{n='HostGroupId';e={[string]$_.Data.HostGroupID}})
        PS
      when :clouds
        <<~PS
          $fogSections['clouds'] = @(Get-SCCloud -VMMServer $script:FogVmmServer |
            Select-Object #{SCVMM_SECTION_FIELDS[:clouds].join(', ')},
              @{n='HostGroupIds';e={@($_.HostGroup | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })}})
        PS
      when :csvs
        <<~PS
          $fogSections['csvs'] = @(
            $fogClusters | ForEach-Object {
              $fogCluster = $_
              @($fogCluster.SharedVolumes) | Where-Object { $null -ne $_ } | ForEach-Object {
                [PSCustomObject]@{ cluster_name = $fogCluster.Name; name = $_.Name; capacity = $_.Capacity; free_space = $_.FreeSpace }
              }
            }
          )
        PS
      else
        fields = [SCVMM_SECTION_FIELDS.fetch(name).join(', '), SCVMM_SECTION_COMPUTED[name]].compact.join(', ')
        "$fogSections['#{name}'] = " \
          "@(#{SCVMM_SECTION_CMDLETS.fetch(name)} -VMMServer $script:FogVmmServer | Select-Object #{fields})"
      end
    end
  end

  class Mock
    # The fixture answers the same filter contract the real read honours:
    # only the named sections answer, and an omitted section decodes to its
    # empty shape.
    def get_scvmm_fabric(sections: nil)
      names = Fog::Hyperv::Utils::Scvmm.section_names(sections)
      data = handle_mock_response(_method: 'get_scvmm_fabric')
      Fog::Hyperv::Utils::Scvmm.slice_fabric(data, names)
    end
  end
end
