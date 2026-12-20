# frozen_string_literal: true

require 'fog/json'
require 'fog/hyperv/utils/host_input'
require 'fog/hyperv/utils/ps_quote'

# What every SCVMM script shares: the options, the wrapper with the VMM connection, and the
# lookup by either id. The url of the resource is the VMM server, so every script runs on its
# own shell. scvmm_lookup.rb, scvmm_create.rb and scvmm_rows.rb hold the rest of this module.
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

  # The compound create's sets that place the machine on a host: the rating
  # pre-step applies to both, and only these compose -JobGroup children. A
  # clone's generation comes from its template — -Generation rides the blank set only.
  HOST_DEPLOYED_SETS = %i[new_vm_from_template new_vm_from_hw_profile].freeze
  GENERATION_SETS = %i[new_vm_from_hw_profile].freeze

  # The fields every SCVMM script reads. VMId is null until the machine is placed, so such a
  # machine is found by ID only. Foreman's notes are the description.
  SCVMM_VM_FIELDS = 'VMId, ID, Name, HostName, ' \
                    "@{Name='Status';Expression={[string]$_.Status}}, " \
                    'Memory, CPUCount, Generation, Description, ' \
                    'IsHighlyAvailable, Location, CloudId, HostClusterName, ' \
                    'DynamicMemoryEnabled, DynamicMemoryMinimumMB, DynamicMemoryMaximumMB, ' \
                    "@{Name='ClusterPreferredOwner';Expression={" \
                    '@($_.ClusterPreferredOwner | Where-Object { $null -ne $_ } | ForEach-Object { $_.Name })}}, ' \
                    "@{Name='TPMEnabled';Expression={ if ($_.PSObject.Properties['TPMEnabled']) { $_.TPMEnabled } else { $null } }}"
  # Computed fields need `else { $null }`: PowerShell 5.1 writes an if without else as {}. Names
  # with acronyms are given in lower case, because uncamelize would break them; @() keeps a
  # single address in an array.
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

      number = whole_number(value, 'hyperv_scvmm_port')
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

    # Fields that are always an array in the contract. PowerShell may answer one value or null,
    # so the decoded rows are corrected here. A missing section becomes its empty shape.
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

    # The wrapper of every SCVMM script: a script block of its own, the functions that print an
    # error answer, the preamble and the body. A failed module import or connection becomes a
    # structured error.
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

    # Imports the module once per runspace and keeps the connection per requested server name;
    # the object's own Name can differ from it. Values are validated and quoted, and nothing
    # compiles code, so Constrained Language Mode works.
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

  # Runs one SCVMM script on the shell of the endpoint and answers the decoded object. A script
  # that changes something is never retried, because a lost answer does not mean that it did not
  # run.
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

# These files add to the module above, so they load after it.
require 'fog/hyperv/utils/scvmm_create'
require 'fog/hyperv/utils/scvmm_lookup'
require 'fog/hyperv/utils/scvmm_rows'
