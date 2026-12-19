# frozen_string_literal: true

require 'fog/json'
require 'logging'

module Fog::Hyperv
  class Compute < Fog::Service
    requires :hyperv_username
    recognizes :hyperv_endpoint, :hyperv_host,
               :hyperv_password,
               :hyperv_transport, :hyperv_realm, :hyperv_service,
               :hyperv_ssl_verify, :hyperv_ca_trust_path,
               :hyperv_client_cert, :hyperv_client_key, :hyperv_key_pass,
               :hyperv_operation_timeout, :hyperv_receive_timeout,
               :hyperv_retry_limit, :hyperv_retry_delay,
               :hyperv_debug, :hyperv_management_mode,
               :hyperv_scvmm_server, :hyperv_scvmm_port

    secrets :hyperv_password, :hyperv_key_pass, :connection

    model_path 'fog/hyperv/compute/models'
    model :bios
    model :cluster
    collection :clusters
    model :cluster_node
    collection :cluster_nodes
    model :cluster_shared_volume
    collection :cluster_shared_volumes
    model :cluster_virtual_machine_role
    collection :cluster_virtual_machine_roles
    model :com_port
    collection :com_ports
    model :dvd_drive
    collection :dvd_drives
    model :firmware
    model :floppy_drive
    collection :floppy_drives
    model :hard_drive
    collection :hard_drives
    model :host
    collection :hosts
    model :integration_service
    collection :integration_services
    model :network_adapter
    model :network_adapter_vlan
    collection :network_adapters
    model :security
    model :server
    collection :servers
    model :switch
    collection :switches
    model :vhd
    collection :vhds

    request_path 'fog/hyperv/compute/requests'
    # The request declarations ride their own file: the SCVMM management-mode
    # surface joins the same list and compute.rb sits at the per-file cap.
    require 'fog/hyperv/compute/request_declarations'

    class Shared
      # The mode/endpoint options both clients read; the predicate below rides
      # the same bag on Real and Mock alike.
      attr_reader :hyperv_management_mode, :hyperv_scvmm_server, :hyperv_scvmm_port

      # The SCVMM management-mode predicate Real and Mock both answer; a blank
      # mode names the direct mode every existing client uses.
      def scvmm?
        @hyperv_management_mode == :scvmm
      end

      protected

      # The SCVMM listing/listen: the central Get-SCVirtualMachine answers
      # every machine in ONE shell (the SCVMM server IS the listing surface —
      # no per-node fan-out). A name or id routes DIRECTLY to the single-VM
      # lookup — native -Name filter, indexed hint, never a client-side scan —
      # the id matching EITHER GUID. A miss answers nil as the
      # old scan did; a name alongside an id still filters the resolved row.
      def scvmm_vm_list(options)
        id = options[:id].to_s
        name = options[:name].to_s
        return get_scvmm_vm if id.empty? && name.empty?

        row =
          begin
            id.empty? ? get_scvmm_vm(name: name) : get_scvmm_vm(id: id)
          rescue Fog::Errors::NotFound
            nil
          end
        return row if row && (name.empty? || row[:name].to_s.casecmp(name).zero?)

        nil
      end

      def requires(opts, *args)
        missing = args - opts.keys
        return if missing.none?

        # base_label is the bare method name on every supported Ruby; parsing the caller string broke on 3.4.
        method = caller_locations(1, 1).first.base_label
        raise(ArgumentError, "#{missing.first} is required for #{method}") if missing.length == 1

        raise(ArgumentError, "#{missing[0...-1].join(', ')}, and #{missing[-1]} are required for #{method}")
      end

      def requires_one(opts, *args)
        missing = args - opts.keys
        return if missing.length < args.length

        method = caller_locations(1, 1).first.base_label
        raise(ArgumentError, "#{missing[0...-1].join(', ')}, or #{missing[-1]} is required for #{method}")
      end
    end

    class Real < Shared
      include Fog::Hyperv::Utils::Winrm
      include Fog::Hyperv::Utils::Scvmm

      attr_reader :logger

      # fog-core hands the whole provider option bag to this one constructor.
      # rubocop:disable-next Metrics/MethodLength
      def initialize(options = {}) # rubocop:disable Style/OptionHash, Lint/MissingSuper -- No super method
        @connections = {}
        # The shell registry's guard exists before the first shell opens: a
        # lazily allocated mutex lets two threads sharing a client race on
        # first use and each registry their own shells.
        @shell_registry_mutex = Mutex.new
        # The endpoint's self-reported names, kept from connect (see local_host_names); always a matchable list.
        @local_host_names = [].freeze
        # Peer certificate verification on https is the default; hyperv_ssl_verify: false (or a YAML 0) is the deliberate opt-out.
        # It is settled before the endpoint check below because the opt-out changes what that check demands of the certificate.
        @hyperv_ssl_verify = case options.fetch(:hyperv_ssl_verify, true)
                             when false, 0, /\A(false|f|no|0)\z/i then false
                             else true
                             end

        # A host-shaped option is validated before it composes or carries an endpoint, by the same rule the connection path uses later.
        @hyperv_endpoint = options[:hyperv_endpoint]
        if @hyperv_endpoint
          Fog::Hyperv::Utils::HostInput.validate_endpoint!(
            @hyperv_endpoint, 'hyperv_endpoint', ssl_verify: @hyperv_ssl_verify
          )
        elsif options[:hyperv_host]
          Fog::Hyperv::Utils::HostInput.validate_host_input!(options[:hyperv_host], 'hyperv_host')
          @hyperv_endpoint = "http://#{options[:hyperv_host]}:5985/wsman"
        else
          raise Fog::Hyperv::Errors::InvalidHostInput,
                'this provider connects to a machine: pass hyperv_endpoint (an http:// or https:// ' \
                'URL) or hyperv_host, and got neither'
        end

        @hyperv_username = options[:hyperv_username]
        @hyperv_password = options[:hyperv_password]
        @hyperv_realm = options[:hyperv_realm]
        @hyperv_service = options[:hyperv_service]
        @hyperv_ca_trust_path = options[:hyperv_ca_trust_path]
        @hyperv_client_cert = options[:hyperv_client_cert]
        @hyperv_client_key = options[:hyperv_client_key]
        @hyperv_key_pass = options[:hyperv_key_pass]

        # :negotiate speaks NTLM (deprecated by its vendor); a realm or client
        # certificate becomes the default transport when named and nothing else is.
        transport = options[:hyperv_transport]
        if transport.is_a?(String)
          transport = transport.strip.downcase.to_sym
          transport = nil if transport.to_s.empty?
        end
        @hyperv_transport = transport || (if @hyperv_realm
                                            :kerberos
                                          else
                                            (@hyperv_client_cert ? :ssl : :negotiate)
                                          end)

        # The SCVMM mode, server, and port; 8100 is the VMM service port, not the WinRM listener.
        @hyperv_management_mode = Fog::Hyperv::Utils::Scvmm.management_mode(options)
        @hyperv_scvmm_server = Fog::Hyperv::Utils::Scvmm.scvmm_server(options)
        @hyperv_scvmm_port = Fog::Hyperv::Utils::Scvmm.scvmm_port(options)

        # Wire-conversation tuning (shell-open wait, receive wait, retry schedule); unset leaves the winrm gem's own defaults.
        @hyperv_operation_timeout = integer_option(options, :hyperv_operation_timeout)
        @hyperv_receive_timeout = integer_option(options, :hyperv_receive_timeout)
        @hyperv_retry_limit = integer_option(options, :hyperv_retry_limit)
        @hyperv_retry_delay = integer_option(options, :hyperv_retry_delay)

        @logger = Logging.logger[Fog::Hyperv]
        if options[:hyperv_debug]
          logger.level = :debug
          logger.add_appenders Logging.appenders.stdout
        end

        connect
      end

      # The default inspect prints the password and the key passphrase.
      def inspect
        "#<#{self.class.name} #{@hyperv_endpoint}>"
      end

      # Is the Hyper-V provider valid - i.e. can it communicate with a Hyper-V install
      # @return [Boolean] is the endpoint running a working Hyper-V setup
      def valid?
        # The SCVMM server runs no Hyper-V WMI: the probe is the server-info read.
        return !get_scvmm_server_info.empty? if scvmm?

        # run_wql already returns the first instance, not the xml_fragment list;
        # a nil or name-less answer is an empty one, and the contract is a Boolean.
        !run_wql('SELECT Name FROM Msvm_ComputerSystem WHERE Caption = "Hosting Computer System"').to_h[:name].to_s.strip.empty?
      rescue StandardError => e
        logger.debug "Validation failed with #{e.class}; #{e.message}"
        false
      end

      # Is the machine joined to a failover cluster? Tri-state and memoised on the client:
      # a confident true, and a permanent refusal the machine itself stated (missing
      # namespace/class), are remembered; a transport failure or unrecognized refusal
      # answers nil WITHOUT memoising, so the next call re-asks.
      # @return [Boolean, nil] true/false is the host's confident answer; nil is "could not tell, ask again".
      def supports_clusters?
        return @supports_clusters if instance_variable_defined?(:@supports_clusters)
        return scvmm_supports_clusters? if scvmm?

        begin
          # run_wql already returns the first instance, and appends /* itself
          answer = run_wql('SELECT Name FROM MSCluster_ResourceGroup', _namespace: 'root/mscluster')
        rescue StandardError => e
          logger.debug "Cluster support checking failed with #{e.class}: #{e.message}"
          # Only a machine-stated refusal earns a memo; the nil is the documented tri-state, not a falsy slip.
          # rubocop:disable-next Style/ReturnNilInPredicateMethodDefinition
          return nil unless cluster_refusal_permanent?(e)

          return @supports_clusters = false
        end

        # A joined host always has a group: never-joined hosts answer empty.
        @supports_clusters = answer.is_a?(Hash) && !answer[:name].to_s.strip.empty?
      end

      private

      # The SCVMM-mode cluster probe rides the fabric read's cluster section
      # (Get-SCVMHostCluster) under the same tri-state: an answered-empty list
      # is a confident no, and ANY transport failure stays nil UNMEMORIZED —
      # a failed read says nothing about the cluster's existence, and a memo
      # would freeze "could not tell" into "no".
      def scvmm_supports_clusters?
        clusters = get_scvmm_fabric(sections: %i[clusters])[:clusters]
        @supports_clusters = clusters.is_a?(Array) && !clusters.empty?
      rescue StandardError => e
        logger.debug "SCVMM cluster probe failed with #{e.class}: #{e.message}"
        nil
      end

      # Standing answers (namespace/class absent, WSMAN 1359 "no cluster exists here"); anything else re-asks.
      def cluster_refusal_permanent?(error)
        error.message.to_s.match?(/invalid namespace|not found|0x8004100e|0x80041010|WSMAN ERROR CODE: 1359|0x8007054f/i)
      end

      # Coerce an option to a positive Integer, naming the bad option rather
      # than quoting Ruby at the caller. Base 10 is explicit for the string
      # form: "08" is eight, not an octal failure, and "010" is ten, not eight.
      def integer_option(options, key)
        value = options[key]
        return if value.nil? || (value.respond_to?(:empty?) && value.empty?)

        number =
          begin
            value.is_a?(String) ? Integer(value, 10) : Integer(value)
          rescue ArgumentError, TypeError
            raise ArgumentError, "#{key} must be a whole number, not #{value.inspect}"
          end
        raise ArgumentError, "#{key} must be positive, not #{value.inspect}" unless number.positive?

        number
      end

      # Management routes first — the all-zero VMId is truthy and would dial Get-VM.
      def nic_management_route?(vm_id:, management_os:)
        management_os || vm_id.to_s.downcase == Fog::Hyperv::MANAGEMENT_OS_VM_ID
      end

      # The selector cmdlist the adapter requests resolve $NIC through.
      def nic_selector_cmdlist(id:, vm_id:, management_os:)
        if nic_management_route?(vm_id: vm_id, management_os: management_os)
          [['$NIC = Get-VMNetworkAdapter', { _by_id: id, management_os: true }]]
        else
          [
            ['$VM = Get-VM', { id: vm_id }],
            ['$NIC = $VM | Get-VMNetworkAdapter', { _by_id: id }]
          ]
        end
      end
    end

    # Mocked version of the provider for use in testing
    class Mock < Shared
      def initialize(options = {}) # rubocop:disable Style/OptionHash, Lint/MissingSuper -- No super method
        # The SAME option parsing the real client runs: a mocked SCVMM client is a mode.
        @hyperv_management_mode = Fog::Hyperv::Utils::Scvmm.management_mode(options)
        @hyperv_scvmm_server = Fog::Hyperv::Utils::Scvmm.scvmm_server(options)
        @hyperv_scvmm_port = Fog::Hyperv::Utils::Scvmm.scvmm_port(options)
      end

      # The service-lifecycle surface the plugin's model and listing layer
      # reaches through; the mocked client answers all three without a machine
      # behind them (a mocked endpoint discovered no names, so it has none).
      def logger
        Logging.logger[Fog::Hyperv]
      end

      def close
        @closed = true
        nil
      end

      # A mock has no shell and no transport to taint: reusable unless closed.
      def reusable?
        !@closed
      end

      def local_host_names
        [].freeze
      end

      # Mock capability probes: with no machine to ask, these read the fixture the request would have been served from.
      #
      # @return [Boolean] would this host answer a management call
      def valid?
        return !handle_mock_response(_method: 'get_scvmm_server_info').empty? if scvmm?

        !handle_mock_response(_method: 'get_vm_host').empty?
      rescue StandardError
        false
      end

      # The mock dataset describes a clustered host; SCVMM mode answers from
      # the fabric fixture's cluster section instead.
      # @return [Boolean] is this host joined to a failover cluster
      def supports_clusters?
        if scvmm?
          get_scvmm_fabric(sections: %i[clusters])[:clusters].any?
        else
          !handle_mock_response(_method: 'get_cluster').empty?
        end
      rescue StandardError
        false
      end

      def method_missing(method, *args)
        if requests.find { |_, k| k == method }
          # Request arguments arrive as a positional Hash and must be splatted into handle_mock_response's keywords.
          handle_mock_response(**(args.first || {}), _method: method)
        else
          super
        end
      end

      def respond_to_missing?(method, include_private = false)
        requests.any? { |_, k| k == method } || super
      end

      def self.method_defined?(method)
        Fog::Hyperv::Compute.requests.any? { |_, k| k == method } || super
      end

      private

      def handle_mock_response(_method: nil, **args)
        # base_label is the bare method name on every supported Ruby; parsing the caller string broke on 3.4.
        _method ||= caller_locations(1, 1).first.base_label

        path = File.join File.dirname(__FILE__), 'compute', 'requests', 'mock_files', "#{_method}.json"
        raise Fog::Errors::MockNotImplemented, "No mocked data for #{path}" unless File.exist? path
        raise Fog::Errors::MockNotImplemented, 'Not implementing skipping of json' if args[:_skip_json]

        ret = Fog::JSON.decode(File.read(path))
        ret = Fog::Hyperv.uncamelize(ret)

        if args[:_return_fields]
          ret = ret.map do |obj|
            obj.slice(*args[:_return_fields])
          end
        end
        ret
      end
    end
  end
end
