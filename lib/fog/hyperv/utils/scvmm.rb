# frozen_string_literal: true

require 'fog/json'
require 'fog/hyperv/utils/host_input'
require 'fog/hyperv/utils/ps_quote'

# The SCVMM management-mode seam: the option parsing both client classes
# share, the script envelope every SCVMM script rides (the VirtualMachineManager
# preamble + the sentinel answer protocol), and the lookup by either id. In
# SCVMM mode the CR url addresses the VMM server's own WinRM listener, so
# every script rides the endpoint's own reused shell — the data plane never
# changes shape.
# hygiene: size-exempt — the repo keeps these SCVMM projections unsplit
# rubocop:disable-next Metrics/ModuleLength -- the size-exempt decision above: the one SCVMM wire surface stays unsplit
module Fog::Hyperv::Utils::Scvmm
  # The contract's fabric sections, in contract order. csvs rides the clusters'
  # SharedVolumes — ONE Get-SCVMHostCluster read feeds both sections.
  SECTIONS = %i[
    server clusters hosts host_groups clouds storage_classifications csvs
    vm_networks vm_subnets logical_switches port_classifications
    mac_pools ip_pools vm_templates hardware_profiles guest_os_profiles
  ].freeze

  DEFAULT_SERVER = 'localhost'
  DEFAULT_PORT = 8100
  MANAGEMENT_MODES = %i[direct scvmm].freeze
  PORT_RANGE = (1..65_535)

  # The compound create's sets that place the machine on a host: the rating
  # pre-step applies to both, and only these compose -JobGroup children. A
  # clone's generation comes from its template — -Generation rides the blank set only.
  HOST_DEPLOYED_SETS = %i[new_vm_from_template new_vm_from_hw_profile].freeze
  GENERATION_SETS = %i[new_vm_from_hw_profile].freeze

  # The projections every SCVMM script selects: the VM object properties the
  # design record names for the field mapping, and the child rows the display
  # summary rides. A library-stored machine's VMId is null until placement —
  # until then it resolves through ID only. Status rides its name
  # and the live object exposes it as no raw property; Description
  # rides as-is — Foreman's notes map to it.
  SCVMM_VM_FIELDS = 'VMId, ID, Name, HostName, ' \
                    "@{Name='Status';Expression={[string]$_.Status}}, " \
                    'Memory, CPUCount, Generation, Description, ' \
                    'IsHighlyAvailable, Location, CloudId, HostClusterName, ' \
                    'DynamicMemoryEnabled, DynamicMemoryMinimumMB, DynamicMemoryMaximumMB, ' \
                    "@{Name='ClusterPreferredOwner';Expression={" \
                    '@($_.ClusterPreferredOwner | Where-Object { $null -ne $_ } | ForEach-Object { $_.Name })}}, ' \
                    "@{Name='TPMEnabled';Expression={ if ($_.PSObject.Properties['TPMEnabled']) { $_.TPMEnabled } else { $null } }}"
  # The binding rides the adapter's TYPED references, not flat VMNetworkId-style
  # properties (measured absent); [string] keeps a GUID a string, unbound answers nil.
  # Every unbound-reference computed property carries an explicit else { $null }:
  # PS 5.1 serializes an if-without-else that took no branch as {} — an empty
  # object where the contract promises null. The five fields whose
  # names uncamelize mangles (acronym runs, IPv4/IPv6, VLan) project canonical
  # lowercase keys; @() keeps a single address from riding a bare scalar.
  SCVMM_ADAPTER_FIELDS = 'Id, VMId, Name, ' \
                         "@{Name='VMNetworkId';Expression={if ($_.VMNetwork) { [string]$_.VMNetwork.Id } else { $null }}}, " \
                         "@{Name='VMNetworkName';Expression={$_.VMNetwork.Name}}, " \
                         "@{Name='VMSubnetId';Expression={if ($_.VMSubnet) { [string]$_.VMSubnet.Id } else { $null }}}, " \
                         "@{Name='VMSubnetName';Expression={$_.VMSubnet.Name}}, " \
                         "@{Name='LogicalSwitchId';Expression={if ($_.LogicalSwitch) { [string]$_.LogicalSwitch.Id } else { $null }}}, " \
                         "@{Name='LogicalSwitchName';Expression={$_.LogicalSwitch.Name}}, " \
                         "@{Name='PortClassificationId';Expression={if ($_.PortClassification) { " \
                         '[string]$_.PortClassification.Id } else { $null }}}, ' \
                         "@{Name='PortClassificationName';Expression={$_.PortClassification.Name}}, " \
                         'MACAddress, MACAddressPoolId, IPV4AddressPoolId, IPV6AddressPoolId, IsConnected, ' \
                         "@{Name='mac_address_type';Expression={[string]$_.MACAddressType}}, " \
                         "@{Name='ipv4_addresses';Expression={@($_.IPv4Addresses)}}, " \
                         "@{Name='ipv6_addresses';Expression={@($_.IPv6Addresses)}}, " \
                         "@{Name='vlan_enabled';Expression={$_.VLanEnabled}}, " \
                         "@{Name='vlan_id';Expression={$_.VLanID}}"
  # Measured: the drive carries no Path/Size/ControllerType — Path/Size compute via the VirtualHardDisk join; ControllerType: input only.
  SCVMM_DISK_FIELDS = 'Id, VMId, Name, Bus, Lun, ' \
                      "@{Name='Path';Expression={if ($_.VirtualHardDisk) { $_.VirtualHardDisk.Location } else { $null }}}, " \
                      "@{Name='Size';Expression={ $_.VirtualHardDisk.Size }}"
  SCVMM_DVD_FIELDS = 'Id, VMId, Name, Bus, Lun, ControllerType, Path, HostComputerPath'

  # Measured on both verbs: every fabric-REFERENCE parameter of the adapter
  # cmdlets is a TYPED object — a quoted GUID binds nowhere (key => cmdlet, var, label).
  # The pool refs are NOT here (measured: the JobGroup adapter set has no pool
  # parameter) — they ride the post-create grant verbs.
  NIC_OBJECT_REFS = {
    vm_network: ['Get-SCVMNetwork', 'fogNicNetwork', 'VM network'],
    vm_subnet: ['Get-SCVMSubnet', 'fogNicSubnet', 'VM subnet'],
    logical_switch: ['Get-SCLogicalSwitch', 'fogNicSwitch', 'logical switch'],
    logical_network: ['Get-SCLogicalNetwork', 'fogNicLnd', 'logical network'],
    port_classification: ['Get-SCPortClassification', 'fogNicPort', 'port classification']
  }.freeze

  # The sentinel protocol: a script answers a JSON object whose fog_error key
  # names a miss, a refusal, or an infrastructure failure; each crosses the
  # seam as a structured fog error, never a bare RuntimeError.
  NOT_FOUND = 'FOG_SCVMM_NOT_FOUND'
  REFUSED = 'FOG_SCVMM_REFUSED'
  FAILED = 'FOG_SCVMM_ERROR'

  # The probe gates this vocabulary as ONE unit, and the repo's own
  # ModuleLength note is the judgment this eigenclass inherits.
  # rubocop:disable-next Metrics/ClassLength
  class << self
    # Blank names the direct mode every existing client uses; string forms
    # downcase; anything else is refused naming the option.
    def management_mode(options)
      value = options[:hyperv_management_mode]
      return :direct if value.nil? || value.to_s.strip.empty?

      mode = value.is_a?(String) ? value.strip.downcase.to_sym : value
      return mode if MANAGEMENT_MODES.include?(mode)

      raise ArgumentError, "hyperv_management_mode takes :direct or :scvmm and got #{value.inspect}"
    end

    # Blank falls to the localhost default: Get-SCVMMServer
    # -ComputerName localhost on the VMM server itself avoids the Kerberos
    # double-hop. A named value is HostInput-validated, never repaired.
    def scvmm_server(options)
      value = options[:hyperv_scvmm_server]
      return DEFAULT_SERVER if value.nil? || value.to_s.strip.empty?

      Fog::Hyperv::Utils::HostInput.validate_host_input!(value.to_s, 'hyperv_scvmm_server')
    end

    # The VMM service port — 8100 is Learn's own number. Base 10 is explicit
    # for the string form, and refuse-don't-repair names the option: a Float
    # is refused, never truncated into a whole number.
    def scvmm_port(options)
      value = options[:hyperv_scvmm_port]
      return DEFAULT_PORT if value.nil? || value.to_s.strip.empty?

      number =
        begin
          case value
          when String then Integer(value, 10)
          when Integer then value
          else raise TypeError, 'not a whole number'
          end
        rescue ArgumentError, TypeError
          raise ArgumentError, "hyperv_scvmm_port must be a whole number, not #{value.inspect}"
        end
      raise ArgumentError, "hyperv_scvmm_port must be between 1 and 65535, not #{value.inspect}" unless PORT_RANGE.cover?(number)

      number
    end

    # Nil or blank names ALL sections; unknown names are refused naming them;
    # the contract's order wins.
    def section_names(sections)
      return SECTIONS if sections.nil? || (sections.respond_to?(:empty?) && sections.empty?)

      list = Array(sections).map { |section| section.to_s.downcase.to_sym }.uniq
      unknown = list - SECTIONS
      if unknown.any?
        raise ArgumentError,
              "unknown SCVMM fabric section(s) #{unknown.map(&:inspect).join(', ')}; " \
              "the sections are #{SECTIONS.join ', '}"
      end

      list
    end

    # The answer side of the filter: ONLY the named sections answer, and a
    # section the answer omits decodes to its empty shape — never a crash.
    # The Ruby normalization pass the contract's array fields ride: a decoded
    # row can answer a scalar, null, or an array where the contract promises an
    # array — and the unary comma is not the way (PS 5.1's binder mis-reads it),
    # so wrap_rows runs HERE, on the decoded rows.
    NORMALIZED_ARRAY_FIELDS = {
      clouds: %i[host_group_ids],
      mac_pools: %i[host_group_ids],
      vm_subnets: %i[subnet_vlans]
    }.freeze

    def slice_fabric(data, names)
      names.each_with_object({}) do |name, out|
        value = data[name]
        out[name] =
          if value.nil?
            name == :server ? {} : []
          elsif NORMALIZED_ARRAY_FIELDS.key?(name) && value.is_a?(Array)
            value.map { |row| normalize_array_fields(row, name) }
          else
            value
          end
      end
    end

    def normalize_array_fields(row, name)
      return row unless row.is_a?(Hash)

      NORMALIZED_ARRAY_FIELDS[name].each_with_object(row.dup) do |field, normalized|
        normalized[field] = Fog::Hyperv.wrap_rows(row[field])
      end
    end

    # The envelope every SCVMM script rides: an isolated scriptblock whose
    # preference changes die with it, the two sentinel emitters the bodies
    # call, the preamble (one-time import + cached connection), then the body;
    # the catch answers the infrastructure sentinel so a module-import or
    # connection failure crosses as a structured error.
    def wrap_script(body, server:, port:)
      <<~PS
        & {
          $ProgressPreference = 'SilentlyContinue'
          $WarningPreference = 'SilentlyContinue'
          function Fog-ScvmmJson($fogObject) { ConvertTo-Json -Compress -Depth 8 -InputObject $fogObject }
          function Fog-ScvmmSentinel($fogKind, $fogMessage) {
            ConvertTo-Json -Compress -InputObject ([PSCustomObject]@{ fog_error = $fogKind; message = $fogMessage })
          }
          try {
        #{indent(preamble(server: server, port: port))}
        #{indent(body)}
          } catch {
            $fogMsg = if ($_.Exception.Message) { $_.Exception.Message } else { "$_" }
            Fog-ScvmmSentinel '#{FAILED}' "$fogMsg"
          }
        }
      PS
    end

    # The preamble: the module import paid ONCE per reused runspace (Get-Module
    # guards it), the VMM connection cached per REQUESTED server name (not the
    # object's Name — -ComputerName localhost can answer an FQDN Name, and a
    # Name comparison would miss every time). Every interpolated value is
    # HostInput-validated and PsQuote-quoted; zero Add-Type keeps the
    # composition WDAC / Constrained Language Mode safe.
    def preamble(server:, port:)
      server = Fog::Hyperv::Utils::HostInput.validate_host_input!(server.to_s, 'hyperv_scvmm_server')
      unless port.is_a?(Integer) && PORT_RANGE.cover?(port)
        raise ArgumentError, "hyperv_scvmm_port must be between 1 and 65535, not #{port.inspect}"
      end

      <<~PS
        $fogServer = #{Fog::Hyperv::Utils::PsQuote.quote(server)}
        if (-not (Get-Module -Name VirtualMachineManager)) {
          Import-Module -Name VirtualMachineManager -ErrorAction Stop | Out-Null
        }
        if (-not $script:FogVmmServer -or $script:FogVmmServerName -ne $fogServer -or $script:FogVmmServerPort -ne #{port} -or -not $script:FogVmmServer.IsConnected) {
          $script:FogVmmServer = Get-SCVMMServer -ComputerName $fogServer -TCPPort #{port} -ErrorAction Stop
          $script:FogVmmServerName = $fogServer
          $script:FogVmmServerPort = #{port}
        }
      PS
    end

    # The server-info body: the cached connection's identity. The SCVMM server
    # runs no Hyper-V WMI, so this read IS the SCVMM-mode connection probe.
    def server_info_body(server:)
      server = Fog::Hyperv::Utils::HostInput.validate_host_input!(server.to_s, 'hyperv_scvmm_server')
      <<~PS
        $fogOut = [PSCustomObject]@{
          name = $script:FogVmmServer.Name
          product_version = $script:FogVmmServer.ProductVersion
          fqdn = #{Fog::Hyperv::Utils::PsQuote.quote(server)}
        }
        Fog-ScvmmJson $fogOut
      PS
    end

    # The identity lookup: Get-SCVirtualMachine has no -VMId parameter, so
    # the match is client-side — EITHER the Hyper-V VMId or the SCVMM ID
    # resolves, which is how a direct-mode bootdisk vm_id and an in-flight
    # scvmm_id both find their machine.
    def vm_lookup_snippet(id:, scvmm_id: nil)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(id.to_s)
      hint = scvmm_id.to_s
      return vm_lookup_scan(quoted) unless Fog::Hyperv::Utils::ClusterCapacity::GUID_SHAPE.match?(hint)

      quoted_hint = Fog::Hyperv::Utils::PsQuote.quote(hint)
      if id.to_s.strip.empty?
        # The hint IS the ref: the indexed lookup answers it (a miss answers
        # in 0.06 s — the fallback exists for a stale hint, not a slow miss).
        <<~PS
          $fogVM = try { Get-SCVirtualMachine -VMMServer $script:FogVmmServer -ID #{quoted_hint} -ErrorAction Stop } catch { $null }
        PS
      else
        # The indexed -ID lookup first, VERIFIED under both GUIDs — a stale
        # hint falls back to the full scan, never binds the wrong machine.
        <<~PS
          $fogVM = try { Get-SCVirtualMachine -VMMServer $script:FogVmmServer -ID #{quoted_hint} -ErrorAction Stop } catch { $null }
          if ($null -eq $fogVM -or ([string]$fogVM.VMId -ne #{quoted} -and [string]$fogVM.ID -ne #{quoted})) {
            $fogVM = Get-SCVirtualMachine -VMMServer $script:FogVmmServer |
              Where-Object { $_.VMId -eq #{quoted} -or $_.ID -eq #{quoted} } |
              Select-Object -First 1
          }
        PS
      end
    end

    def vm_lookup_scan(quoted)
      <<~PS
        $fogVM = Get-SCVirtualMachine -VMMServer $script:FogVmmServer |
          Where-Object { $_.VMId -eq #{quoted} -or $_.ID -eq #{quoted} } |
          Select-Object -First 1
      PS
    end

    # The miss sentinel as ONE single-quoted literal: composed in Ruby, PsQuote-quoted
    # whole — a hostile id/name never rides a subexpression (a double-quoted message would).
    def not_found_sentinel(label, ref)
      "Fog-ScvmmSentinel '#{NOT_FOUND}' #{Fog::Hyperv::Utils::PsQuote.quote("no #{label} matches #{ref}")}"
    end

    # The shared resolve-and-refuse block every lookup rides: ONE cmdlet, ONE
    # variable, ONE ref. The match fragment interpolates only the PsQuote-quoted
    # ref (single-quoted — never interpolated), the sentinel rides
    # not_found_sentinel's whole-string quoting.
    def require_object_snippet(cmdlet:, var:, ref:, label:, matches: nil)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(ref.to_s)
      matches ||= "$_.Id -eq #{quoted}"
      <<~PS
        $#{var} = #{cmdlet} |
          Where-Object { #{matches} } |
          Select-Object -First 1
        if ($null -eq $#{var}) {
          #{not_found_sentinel(label, ref)}
          return
        }
      PS
    end

    # The lookup PLUS the miss sentinel: every VM-targeted body resolves the
    # machine first, and a miss answers FOG_SCVMM_NOT_FOUND — the sentinel
    # protocol turns it into Fog::Errors::NotFound, never a nil-dereference
    # deeper in the script.
    def require_vm_snippet(id:, scvmm_id: nil, label: 'virtual machine')
      ref = id.to_s.strip.empty? ? scvmm_id : id
      <<~PS
        #{vm_lookup_snippet(id: id, scvmm_id: scvmm_id)}
        if ($null -eq $fogVM) {
          #{not_found_sentinel(label, ref)}
          return
        }
      PS
    end

    # The adapter resolved INSIDE the already-resolved VM, with the same miss
    # sentinel: the child's identity never dangles into a nil-dereference.
    def require_adapter_snippet(id:, label: 'virtual network adapter')
      require_object_snippet(cmdlet: 'Get-SCVirtualNetworkAdapter -VM $fogVM -VMMServer $script:FogVmmServer',
                             var: 'fogNic', ref: id, label: label)
    end

    # The disk drive resolved INSIDE the already-resolved VM, same protocol.
    def require_disk_snippet(id:, label: 'virtual hard disk drive')
      require_object_snippet(cmdlet: 'Get-SCVirtualDiskDrive -VM $fogVM -VMMServer $script:FogVmmServer',
                             var: 'fogDisk', ref: id, label: label)
    end

    # A fabric pool resolved by name OR GUID with the same miss sentinel: the
    # grants and the pool-referencing requests name their pool the way every
    # fabric object is named — the caller's choice of either identity shape.
    def require_pool_snippet(cmdlet:, name:, label:)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(name.to_s)
      require_object_snippet(cmdlet: "#{cmdlet} -VMMServer $script:FogVmmServer",
                             var: 'fogPool', ref: name, label: label,
                             matches: "$_.Name -eq #{quoted} -or $_.Id -eq #{quoted}")
    end

    # Get-SCIPAddress takes -IPAddress or -GrantToObjectID, never both. Finds
    # nothing when the address is already released.
    def ip_allocation_snippet(nic:, var:, address:)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(address.to_s)
      <<~PS
        $#{var} = Get-SCIPAddress -VMMServer $script:FogVmmServer -GrantToObjectID #{nic}.Id -Assigned |
          Where-Object { @("$($_.Address)", "$($_.IPAddress)", "$($_.Name)") -contains #{quoted} } |
          Select-Object -First 1
      PS
    end

    def ip_revocation(var)
      "Revoke-SCIPAddress -VMMServer $script:FogVmmServer -AllocatedIPAddress $#{var} -ReturnToPool $true -Force"
    end

    # The typed-object resolutions the disk and create verbs compose ahead of
    # their call: every typed reference binds as a live OBJECT, a quoted name
    # binds nowhere.
    def scvmm_storage_classification_resolution(ref)
      return '' if ref.to_s.strip.empty?

      require_object_snippet(cmdlet: 'Get-SCStorageClassification -VMMServer $script:FogVmmServer',
                             var: 'fogStorageClass', ref: ref, label: 'storage classification',
                             matches: ref_matches(ref))
    end

    def scvmm_hardware_profile_resolution(ref)
      return '' if ref.to_s.strip.empty?

      require_object_snippet(cmdlet: 'Get-SCHardwareProfile -VMMServer $script:FogVmmServer',
                             var: 'fogHwProfile', ref: ref, label: 'hardware profile',
                             matches: ref_matches(ref))
    end

    def scvmm_cloud_resolution(ref)
      return '' if ref.to_s.strip.empty?

      require_object_snippet(cmdlet: 'Get-SCCloud -VMMServer $script:FogVmmServer',
                             var: 'fogCloud', ref: ref, label: 'cloud', matches: ref_matches(ref))
    end

    # The blank-host placement pre-step the compound create composes ahead of
    # its children: the scope resolves candidates by the LIVE identity shape
    # and Get-SCVMHostRating ranks them. No bare rating set exists — the
    # template rating is NewVMHostsTemplate; a no-template source is refused.
    # The scopes ride the LIVE identity shape: cloud .HostGroup (a list) vs
    # host Data.HostGroupID — no HostGroupIds/HostGroupId properties exist.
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
        $fogTree = "$($fogGroup.Path)".ToLower() + '\'
        $fogGroupIds = @($fogGroups | Where-Object {
          $_.Id -eq $fogGroup.Id -or ($fogGroup.Path -and "$($_.Path)".ToLower().StartsWith($fogTree))
        } | ForEach-Object { $_.Id })
        $fogCandidates = @(Get-SCVMHost -VMMServer $script:FogVmmServer |
          Where-Object { $null -ne $_.Data -and $fogGroupIds -contains $_.Data.HostGroupID })
      PS
    end

    # The template rating is NewVMHostsTemplate over the scoped candidates, ranked and topped.
    def scvmm_rating_call(intent)
      return scvmm_rating_refusal unless intent[:vm_template]

      <<~PS
        $fogHost = Get-SCVMHostRating -VMMServer $script:FogVmmServer -VMHost $fogCandidates -VMTemplate $fogTemplate -DiskSpaceGB #{scvmm_rating_disk_gb(intent)} -VMName #{Fog::Hyperv::Utils::PsQuote.quote(intent[:name].to_s)} |
          Where-Object { $_.Rating -gt 0 } |
          Sort-Object Rating -Descending |
          Select-Object -First 1
      PS
    end

    def scvmm_rating_refusal
      <<~PS
        Fog-ScvmmSentinel '#{REFUSED}' 'host rating requires a template source: Get-SCVMHostRating has no bare parameter set on this surface'
        return
      PS
    end

    def scvmm_rating_disk_gb(intent)
      bytes = Array(intent[:hard_drives]).sum { |disk| whole_number(disk[:size], 'hard drive size').to_i }
      (bytes / 1_000_000_000.0).ceil.clamp(1, 65_535)
    end

    # The create's composition builders ride here — the size-exempt home for
    # SCVMM composition: the template and guest-OS-profile resolutions, the
    # duplicate guard, and the auto-placement prelude.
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

    # The blank path auto-selects — the rated branch rides the rating's
    # VMHost (a VMHostRating is NOT a VMHost, measured), the explicit branch
    # resolves the live host by name/computer-name/FQDN; then the cluster's
    # largest-free CSV that fits the need, or the first VMPath whose backing
    # volume fits. No fit refuses, naming the need. The template's own disks
    # stay out of the need: their size shape is unmeasured.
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
        <<~PS
          $fogTarget = $fogHost.VMHost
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

    # No New/Set cmdlet has a TPM parameter: the true
    # form refuses naming the capability; the false form is a no-op, so
    # core's rollback replay of it succeeds unchanged. The edit verb and the
    # finisher refuse through this one builder.
    def scvmm_refuse_tpm!(tpm_enabled)
      return if tpm_enabled.nil? || tpm_enabled == false
      return unless strict_bool(tpm_enabled, 'tpm_enabled')

      raise ArgumentError,
            'TPM is not supported on SCVMM 2025 — no -TPMEnabled parameter exists on any ' \
            'New-SCVirtualMachine or Set-SCVirtualMachine set'
    end

    # The preferred owners resolve to live VMHost objects IN ORDER — the
    # failover priority is the caller's array order verbatim, never a sort.
    # A miss names the owner and emits the sentinel before any write composes.
    def scvmm_owner_resolution(preferred_owners)
      return '' if preferred_owners.empty?

      lines = ['$fogOwners = @()', '$fogHostRows = @(Get-SCVMHost -VMMServer $script:FogVmmServer)']
      preferred_owners.each do |owner|
        quoted = Fog::Hyperv::Utils::PsQuote.quote(owner.to_s)
        lines << <<~PS
          $fogOwner = $fogHostRows |
            Where-Object { $_.Name -eq #{quoted} -or $_.ComputerName -eq #{quoted} -or $_.FQDN -eq #{quoted} } | Select-Object -First 1
          if ($null -eq $fogOwner) {
            #{not_found_sentinel('virtual machine host', owner)}
            return
          }
          $fogOwners += $fogOwner
        PS
      end
      lines.join("\n")
    end

    def ref_matches(ref)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(ref.to_s)
      "$_.Id -eq #{quoted} -or $_.Name -eq #{quoted}"
    end

    # The shared new-disk composition. Every new-disk parameter set REQUIRES
    # bus, lun, the controller switch, the disk-type switch, and the size in
    # MB. The controller defaults to SCSI and the disk type to -Dynamic.
    # rubocop:disable-next Metrics/ParameterLists -- the wire contract names every parameter
    def scvmm_disk_drive_args(bus:, lun:, controller_type:, path:, file_name:, size:,
                              storage_classification: nil, fallback_path: nil)
      scsi = disk_controller!(controller_type)
      parts = ["-Bus #{disk_axis!(bus, 'bus', 0..3)}", "-LUN #{disk_axis!(lun, 'lun', scsi ? (0..63) : (0..1))}"]
      parts << (scsi ? '-SCSI' : '-IDE')
      parts << '-Dynamic'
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

    # One resolution block per ref that is present (the template-resolution
    # pattern + the miss sentinel), composed ahead of the verb.
    def nic_object_resolutions(refs, seen: nil)
      refs.filter_map do |key, ref|
        spec = NIC_OBJECT_REFS[key]
        next if spec.nil? || ref.to_s.strip.empty?

        cmdlet, var, label = spec
        # Each distinct ref is looked up once and keeps its own variable.
        if seen
          pair = [cmdlet, ref.to_s]
          next if seen.key?(pair)

          taken = seen.keys.count { |seen_cmdlet, _ref| seen_cmdlet == cmdlet }
          var = "#{var}#{taken + 1}" if taken.positive?
          seen[pair] = var
        end
        quoted = Fog::Hyperv::Utils::PsQuote.quote(ref.to_s)
        require_object_snippet(cmdlet: "#{cmdlet} -VMMServer $script:FogVmmServer",
                               var: var, ref: ref, label: label,
                               matches: "$_.Id -eq #{quoted} -or $_.Name -eq #{quoted}")
      end.join("\n")
    end

    # The variable a create's earlier lookup stored this ref in.
    def nic_object_var(key, ref, seen)
      "$#{seen.fetch([NIC_OBJECT_REFS.fetch(key).first, ref.to_s])}"
    end

    # The NIC wire list — the probe's VM-set surface — as ONE list of PS
    # fragments both NIC verbs compose from (shared parameters cannot drift).
    # Fabric refs ride resolution VARIABLES; MAC/VLAN ride as literals.
    def nic_param_parts(vm_network: nil, vm_subnet: nil, logical_switch: nil, # rubocop:disable Metrics/ParameterLists
                        logical_network: nil, port_classification: nil, vlans_enabled: nil, vlan_id: nil,
                        mac_address: nil, mac_address_type: nil)
      parts = []
      parts << '-VMNetwork $fogNicNetwork' unless vm_network.to_s.strip.empty?
      parts << '-VMSubnet $fogNicSubnet' unless vm_subnet.to_s.strip.empty?
      parts << '-LogicalSwitch $fogNicSwitch' unless logical_switch.to_s.strip.empty?
      parts << '-LogicalNetwork $fogNicLnd' unless logical_network.to_s.strip.empty?
      parts << '-PortClassification $fogNicPort' unless port_classification.to_s.strip.empty?
      unless vlans_enabled.nil?
        flag = strict_bool(vlans_enabled, 'vlans_enabled')
        parts << (flag ? '-VLanEnabled $true' : '-VLanEnabled $false')
      end
      parts << "-VLanID #{whole_number(vlan_id, 'vlan_id')}" unless vlan_id.nil?
      parts << "-MACAddress #{Fog::Hyperv::Utils::PsQuote.quote(mac_address.to_s)}" if mac_address
      parts << "-MACAddressType #{Fog::Hyperv::Utils::PsQuote.quote(mac_address_type.to_s)}" if mac_address_type
      parts
    end

    # The SCVMM Status strings the design record names, mapped to the model's
    # VM_STATE enum. A status this map cannot name degrades to nil — the same
    # fail-open shape as the fabric's empty sections — so an unexpected wire
    # value never crashes a model merge.
    VM_STATE_MAP = {
      'running' => :Running, 'off' => :Off, 'stopped' => :Off, 'poweroff' => :Off,
      'starting' => :Starting, 'stopping' => :Stopping,
      'paused' => :Paused, 'saved' => :Saved
    }.freeze

    # A clone's generation comes from its template/source on the wire (1/2);
    # the model carries the enum symbols its own reads answer.
    VM_GENERATION_MAP = { 1 => :BIOS, 2 => :UEFI, '1' => :BIOS, '2' => :UEFI }.freeze

    def vm_state(status)
      VM_STATE_MAP[status.to_s.strip.downcase]
    end

    def vm_generation(value)
      VM_GENERATION_MAP[value.is_a?(String) ? value.strip : value]
    end

    # Strict booleans only — a truthy string or injection payload is refused
    # naming the option; the flag rides as the literal $true/$false or nothing.
    def strict_bool(value, option)
      return true if value == true
      return false if value == false

      raise ArgumentError, "#{option} must be true or false, not #{value.inspect}"
    end

    # Whole-number coercion for the wire's numeric parameters: nil stays nil,
    # the string form reads base 10, anything else — a Float included — is
    # refused verbatim naming the parameter (refuse-don't-repair, never truncates).
    def whole_number(value, option)
      return nil if value.nil?

      case value
      when String then Integer(value, 10)
      when Integer then value
      else raise TypeError, 'not a whole number'
      end
    rescue ArgumentError, TypeError
      raise ArgumentError, "#{option} must be a whole number, not #{value.inspect}"
    end

    # The row mapping: a cmdlet row answers the model's attribute names —
    # VMId IS Server#id, the SCVMM ID rides as scvmm_id, Memory is MB while
    # the model carries bytes — and every unmappable value degrades to nil
    # instead of crashing the merge it feeds.
    def vm_row(row)
      row ||= {}
      {
        id: row[:vm_id],
        scvmm_id: row[:id],
        name: row[:name],
        computer_name: row[:host_name],
        state: vm_state(row[:status]),
        scvmm_status: row[:status],
        memory_startup: row[:memory] && (row[:memory].to_i * 1_048_576),
        memory_minimum: row[:dynamic_memory_minimum_mb] && (row[:dynamic_memory_minimum_mb].to_i * 1_048_576),
        memory_maximum: row[:dynamic_memory_maximum_mb] && (row[:dynamic_memory_maximum_mb].to_i * 1_048_576),
        dynamic_memory_enabled: row[:dynamic_memory_enabled],
        processor_count: row[:cpu_count],
        generation: vm_generation(row[:generation]),
        is_clustered: row[:is_highly_available],
        highly_available: row[:is_highly_available],
        preferred_owners: Fog::Hyperv.wrap_rows(row[:cluster_preferred_owner]),
        tpm_enabled: row[:tpm_enabled],
        path: row[:location],
        cloud_id: row[:cloud_id],
        host_cluster_name: row[:host_cluster_name],
        notes: row[:description]
      }
    end

    # The adapter-row normalizer: PS 5.1 answers {} where the contract promises
    # null, and a single address can ride a bare scalar where the contract
    # promises an array — every row crosses through here before the model sees
    # it (wrap_rows is the one wrap).
    def adapter_row(row)
      return nil if row.nil?

      normalized = row.each_with_object({}) do |(key, value), out|
        out[key] = value == {} ? nil : value
      end
      normalized[:ipv4_addresses] = Fog::Hyperv.wrap_rows(normalized[:ipv4_addresses])
      normalized[:ipv6_addresses] = Fog::Hyperv.wrap_rows(normalized[:ipv6_addresses])
      normalized
    end

    # The create answer's row: `:id` carries the VM ID (or
    # the SCVMM `ID` while unplaced) so the consumer's uuid is never blank.
    def create_vm_row(row)
      mapped = vm_row(row)
      mapped[:id] = mapped[:id].to_s.strip.empty? ? mapped[:scvmm_id] : mapped[:id]
      mapped
    end

    # The power-verb envelope the start/stop/restart requests share: resolve
    # the machine by either id, run the verbs in order — suppress whatever they emit
    # so the answer stream stays ONE JSON object — and answer the verdict.
    def power_verb_body(id:, verb:, verdict:, scvmm_id: nil)
      <<~PS
        #{require_vm_snippet(id: id, scvmm_id: scvmm_id)}
        #{Array(verb).map { |name| "$null = #{name} -VM $fogVM" }.join("\n")}
        $fogOut = [PSCustomObject]@{ #{verdict} = $true }
        Fog-ScvmmJson $fogOut
      PS
    end

    # The answer protocol: JSON plus uncamelize on success; the sentinels map
    # to the fog error surface, and an empty, undecodable, or non-object
    # answer is a ServiceError — nothing bare crosses the seam.
    def decode(out)
      body = out.stdout.to_s.strip
      raise Fog::Hyperv::Errors::ServiceError, 'the SCVMM read answered nothing' if body.empty?

      reply = begin
        Fog::Hyperv.uncamelize(Fog::JSON.decode(body))
      rescue StandardError
        raise Fog::Hyperv::Errors::ServiceError, 'the SCVMM read answered no decodable JSON'
      end
      raise Fog::Hyperv::Errors::ServiceError, 'the SCVMM read answered no decodable JSON object' unless reply.is_a?(Hash)

      case reply[:fog_error]
      when NOT_FOUND then raise Fog::Errors::NotFound, reply[:message].to_s
      when REFUSED then raise Fog::Hyperv::Errors::OperationRefused, reply[:message].to_s
      when FAILED then raise Fog::Hyperv::Errors::ServiceError, reply[:message].to_s
      end
      reply
    end

    # One margin's worth of re-indentation for a fragment riding the envelope;
    # blank lines pass through untouched.
    def indent(fragment, margin = '    ')
      fragment.lines.map { |line| line.strip.empty? ? line : margin + line }.join
    end
    private :indent
  end

  # One SCVMM script on the endpoint's own reused shell — the SCVMM server IS
  # the endpoint in this mode, so the script rides the primary connection and
  # the shell registry like every other request. The preamble's import and
  # connection are paid once per shell; this call pays one RTT.
  # A mutating script is NEVER retried on a dead shell (a lost response after
  # the host ran it would run it again); only reads opt in, and a non-retryable
  # shell-lost error evicts the dead shell for the next caller.
  # @param body [String] the PowerShell body, composed by this module's builders
  # @param retryable [Boolean] may a lost FIRST round trip repeat the call
  # @return [Hash] the decoded, uncamelized answer
  def run_scvmm_script(body, retryable: false)
    script = Fog::Hyperv::Utils::Scvmm.wrap_script(body, server: hyperv_scvmm_server, port: hyperv_scvmm_port)
    out =
      begin
        run_cmd(script, _skip_json: true, _retryable: retryable)
      rescue Fog::Hyperv::Errors::ServiceError
        raise
      rescue StandardError => e
        raise Fog::Hyperv::Errors::ServiceError,
              "the SCVMM read failed at the transport: #{e.class}: #{e.message}"
      end
    Fog::Hyperv::Utils::Scvmm.decode(out)
  end
end
