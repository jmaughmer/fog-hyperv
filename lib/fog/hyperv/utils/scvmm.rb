# frozen_string_literal: true

require 'fog/json'
require 'fog/hyperv/utils/host_input'
require 'fog/hyperv/utils/ps_quote'

# The SCVMM management-mode seam: the option parsing both client classes
# share, the script envelope every SCVMM script rides (the VirtualMachineManager
# preamble + the sentinel answer protocol), and the D3 identity lookup. In
# SCVMM mode the CR url addresses the VMM server's own WinRM listener, so
# every script rides the endpoint's own reused shell — the data plane never
# changes shape.
# hygiene: size-exempt — the repo keeps these SCVMM projections unsplit
module Fog::Hyperv::Utils::Scvmm
  # The contract's fabric sections, in contract order. csvs rides the clusters'
  # SharedVolumes — ONE Get-SCVMHostCluster read feeds both sections.
  SECTIONS = %i[
    server clusters hosts host_groups clouds storage_classifications csvs
    vm_networks vm_subnets logical_switches port_classifications
    mac_pools ip_pools vm_templates hardware_profiles
  ].freeze

  DEFAULT_SERVER = 'localhost'
  DEFAULT_PORT = 8100
  MANAGEMENT_MODES = %i[direct scvmm].freeze
  PORT_RANGE = (1..65_535)

  # The projections every Phase 2 script selects: the VM object properties the
  # design record names for the field mapping, and the child rows the display
  # summary rides. A library-stored machine's VMId is null until placement —
  # it resolves through ID only (the D3 async window).
  # Status rides its name and HasCheckpoints derives from VMCheckpoints —
  # the live object exposes neither as a raw property (measured).
  SCVMM_VM_FIELDS = 'VMId, ID, Name, HostName, ' \
                    "@{Name='Status';Expression={[string]$_.Status}}, " \
                    'Memory, CPUCount, Generation, ' \
                    'IsHighlyAvailable, Location, CloudId, HostClusterName, ' \
                    "@{Name='HasCheckpoints';Expression={@($_.VMCheckpoints | Where-Object { $_ }).Count -gt 0}}"
  # The binding rides the adapter's TYPED references, not flat VMNetworkId-style
  # properties (measured absent); [string] keeps a GUID a string, unbound answers nil.
  # Every unbound-reference computed property carries an explicit else { $null }:
  # PS 5.1 serializes an if-without-else that took no branch as {} — an empty
  # object where the contract promises null (measured). The five fields whose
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

    # Blank falls to the localhost default — the D1 posture: Get-SCVMMServer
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

    # The D3 identity lookup: Get-SCVirtualMachine has no -VMId parameter, so
    # the match is client-side — EITHER the Hyper-V VMId or the SCVMM ID
    # resolves, which is how a direct-mode bootdisk vm_id and an in-flight
    # scvmm_id both find their machine.
    def vm_lookup_snippet(id:)
      quoted = Fog::Hyperv::Utils::PsQuote.quote(id.to_s)
      <<~PS
        $fogVM = @(Get-SCVirtualMachine -VMMServer $script:FogVmmServer |
          Where-Object { $_.VMId -eq #{quoted} -or $_.ID -eq #{quoted} }) |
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
        $#{var} = @(#{cmdlet} |
          Where-Object { #{matches} }) |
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
    def require_vm_snippet(id:, label: 'virtual machine')
      <<~PS
        #{vm_lookup_snippet(id: id)}
        if ($null -eq $fogVM) {
          #{not_found_sentinel(label, id)}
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

    # One resolution block per ref that is present (the template-resolution
    # pattern + the miss sentinel), composed ahead of the verb.
    def nic_object_resolutions(refs)
      refs.filter_map do |key, ref|
        spec = NIC_OBJECT_REFS[key]
        next if spec.nil? || ref.to_s.strip.empty?

        cmdlet, var, label = spec
        quoted = Fog::Hyperv::Utils::PsQuote.quote(ref.to_s)
        require_object_snippet(cmdlet: "#{cmdlet} -VMMServer $script:FogVmmServer",
                               var: var, ref: ref, label: label,
                               matches: "$_.Id -eq #{quoted} -or $_.Name -eq #{quoted}")
      end.join("\n")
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
    # fail-open shape as the fabric's empty sections — so an unexpected Phase 7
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

    # The D3 row mapping: a cmdlet row answers the model's attribute names —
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
        memory_startup: row[:memory] && (row[:memory].to_i * 1_048_576),
        processor_count: row[:cpu_count],
        generation: vm_generation(row[:generation]),
        is_clustered: row[:is_highly_available],
        path: row[:location],
        cloud_id: row[:cloud_id],
        host_cluster_name: row[:host_cluster_name],
        has_checkpoints: row[:has_checkpoints]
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

    # The create answer's row: `:id` carries the D3 wire identity (VMId, or
    # the SCVMM `ID` while unplaced) so the consumer's uuid is never blank.
    def create_vm_row(row)
      mapped = vm_row(row)
      mapped[:id] = mapped[:id].to_s.strip.empty? ? mapped[:scvmm_id] : mapped[:id]
      mapped
    end

    # The power-verb envelope the start/stop/restart requests share: resolve
    # the machine (the D3 rule), run the verb — suppress whatever it emits so
    # the answer stream stays ONE JSON object — and answer the verdict.
    def power_verb_body(id:, verb:, verdict:)
      <<~PS
        #{require_vm_snippet(id: id)}
        $null = #{verb} -VM $fogVM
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
