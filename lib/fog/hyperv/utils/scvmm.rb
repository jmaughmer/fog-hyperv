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
    def slice_fabric(data, names)
      names.each_with_object({}) do |name, out|
        value = data[name]
        out[name] = if value.nil?
                      name == :server ? {} : []
                    else
                      value
                    end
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
        if (-not $script:FogVmmServer -or $script:FogVmmServerName -ne $fogServer) {
          $script:FogVmmServer = Get-SCVMMServer -ComputerName $fogServer -TCPPort #{port} -ErrorAction Stop
          $script:FogVmmServerName = $fogServer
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
  # @param body [String] the PowerShell body, composed by this module's builders
  # @return [Hash] the decoded, uncamelized answer
  def run_scvmm_script(body)
    script = Fog::Hyperv::Utils::Scvmm.wrap_script(body, server: hyperv_scvmm_server, port: hyperv_scvmm_port)
    out =
      begin
        run_cmd(script, _skip_json: true)
      rescue Fog::Hyperv::Errors::ServiceError
        raise
      rescue StandardError => e
        raise Fog::Hyperv::Errors::ServiceError,
              "the SCVMM read failed at the transport: #{e.class}: #{e.message}"
      end
    Fog::Hyperv::Utils::Scvmm.decode(out)
  end
end
