# frozen_string_literal: true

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
               :hyperv_debug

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
    request :add_cluster_virtual_machine_role
    request :add_vm_dvd_drive
    request :add_vm_hard_disk_drive
    request :add_vm_network_adapter
    request :attach_vm_boot_dvd
    request :connect_vm_network_adapter
    request :convert_vm_network_adapter
    request :disable_vm_integration_service
    request :disable_vm_tpm
    request :disconnect_vm_network_adapter
    request :eject_vm_dvd_drive
    request :enable_vm_integration_service
    request :enable_vm_tpm
    request :fetch_url_to_path
    request :get_cluster
    request :get_cluster_node
    request :get_cluster_shared_volume
    request :get_cluster_virtual_machine_role
    request :get_vhd
    request :get_vm
    request :get_vm_bios
    request :get_vm_com_port
    request :get_vm_display_summary
    request :get_vm_dvd_drive
    request :get_vm_firmware
    request :get_vm_floppy_disk_drive
    request :get_vm_group
    request :get_vm_hard_disk_drive
    request :get_vm_host
    request :get_vm_host_cluster
    request :get_vm_host_sbt
    request :get_vm_integration_service
    request :get_vm_key_protector
    request :get_vm_network_adapter
    request :get_vm_network_adapter_vlan
    request :get_vm_security
    request :get_vm_switch
    request :new_vhd
    request :new_vm
    request :new_vm_switch
    request :optimize_vhd
    request :remove_cluster_virtual_machine_role
    request :remove_file
    request :remove_files
    request :remove_item
    request :remove_vm
    request :remove_vm_dvd_drive
    request :remove_vm_hard_disk_drive
    request :remove_vm_network_adapter
    request :remove_vm_switch
    request :rename_vm
    request :rename_vm_network_adapter
    request :rename_vm_switch
    request :resize_vhd
    request :restart_vm
    request :resume_vm
    request :save_vm
    request :set_cluster_virtual_machine_role_auto_failback
    request :set_cluster_virtual_machine_role_owner_nodes
    request :set_vm
    request :set_vm_bios
    request :set_vm_com_port
    request :set_vm_dvd_drive
    request :set_vm_firmware
    request :set_vm_floppy_disk_drive
    request :set_vm_hard_disk_drive
    request :set_vm_key_protector
    request :set_vm_network_adapter
    request :set_vm_network_adapter_vlan
    request :set_vm_security
    request :set_vm_switch
    request :start_vm
    request :stop_vm
    request :suspend_vm

    class Shared
      def version
        '0.0'
      end

      protected

      def requires(opts, *args)
        missing = args - opts.keys
        return if missing.none?

        # base_label is the bare method name on every supported Ruby; parsing the caller string broke on 3.4.
        method = caller_locations(1, 1).first.base_label
        raise(ArgumentError, "#{missing.first} is required for #{method}") if missing.length == 1
        raise(ArgumentError, "#{missing[0...-1].join(', ')}, and #{missing[-1]} are required for #{method}") if missing.any?
      end

      def requires_one(opts, *args)
        missing = args - opts.keys
        return if missing.length < args.length

        method = caller_locations(1, 1).first.base_label
        raise(ArgumentError, "#{missing[0...-1].join(', ')}, or #{missing[-1]} is required for #{method}")
      end

      def requires_version(required_version)
        # base_label is the bare method name on every supported Ruby; parsing the caller string broke on 3.4.
        method = caller_locations(1, 1).first.base_label.split('_')
        method = "#{method[0].capitalize}-#{Fog::Hyperv.camelize(method[1..].join('_'))}"

        raise Fog::Hyperv::Errors::VersionError.new(required_version, version, method) \
          unless Gem::Version.new(version) >= Gem::Version.new(required_version)
      end
    end

    class Real < Shared
      include Fog::Hyperv::Utils::Winrm

      attr_reader :logger

      # fog-core hands the whole provider option bag to this one constructor.
      # rubocop:disable-next Metrics/MethodLength
      def initialize(options = {}) # rubocop:disable Style/OptionHash, Lint/MissingSuper -- No super method
        require 'fog/json'
        require 'logging'

        @connections = {}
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

        # Wire-conversation tuning (shell-open wait, receive wait, retry schedule); unset leaves the winrm gem's own defaults.
        @hyperv_operation_timeout = integer_option(options, :hyperv_operation_timeout)
        @hyperv_receive_timeout = integer_option(options, :hyperv_receive_timeout)
        @hyperv_retry_limit = integer_option(options, :hyperv_retry_limit)
        @hyperv_retry_delay = integer_option(options, :hyperv_retry_delay)

        # Hide NEGOTIATE logging from WinRM to reduce log spam when debugging
        Logging.logger['WinRM::HTTP::HttpNegotiate'].level = :error

        @logger = Logging.logger[Fog::Hyperv]
        if options[:hyperv_debug]
          logger.level = :debug
          logger.add_appenders Logging.appenders.stdout
        end

        connect
      end

      # Is the provider communicating with a Hyper-V install on the local machine
      def local?
        false # @hyperv_endpoint.nil?
      end

      # Is the Hyper-V provider valid - i.e. can it communicate with a Hyper-V install
      # @return [Boolean] is the endpoint running a working Hyper-V setup
      def valid?
        if local?
          run_cmd('Get-VMHost', _return_fields: :name) && true
        else
          # run_wql already returns the first instance, not the xml_fragment list
          run_wql('SELECT Name FROM Msvm_ComputerSystem WHERE Caption = "Hosting Computer System"')[:name] && true
        end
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

        begin
          # run_wql already returns the first instance, and appends /* itself
          answer = run_wql('SELECT Name FROM MSCluster_ResourceGroup', _namespace: 'root/mscluster')
        rescue StandardError => e
          logger.debug "Cluster support checking failed with #{e.class}: #{e.message}"
          # Only a refusal the machine itself stated earns a memo; a transport failure re-asks.
          # The nil is the documented tri-state "could not tell", not a falsy slip.
          # rubocop:disable-next Style/ReturnNilInPredicateMethodDefinition
          return nil unless cluster_refusal_permanent?(e)

          return @supports_clusters = false
        end

        # A joined host always has a group: never-joined hosts answer empty (measured live).
        @supports_clusters = answer.is_a?(Hash) && !answer[:name].to_s.strip.empty?
      end

      private

      # Standing answers (namespace/class absent, WSMAN 1359 "no cluster exists here"); anything else re-asks.
      def cluster_refusal_permanent?(error)
        error.message.to_s.match?(/invalid namespace|not found|0x8004100e|0x80041010|WSMAN ERROR CODE: 1359|0x8007054f/i)
      end

      # Coerce an option to an Integer, naming the bad option rather than quoting Ruby at the caller.
      def integer_option(options, key)
        value = options[key]
        return if value.nil? || (value.respond_to?(:empty?) && value.empty?)

        Integer(value)
      rescue ArgumentError, TypeError
        raise ArgumentError, "#{key} must be a whole number, not #{value.inspect}"
      end
    end

    # Mocked version of the provider for use in testing
    class Mock < Shared
      def initialize(_options = {}) # rubocop:disable Lint/MissingSuper -- No super method
        require 'fog/json'
      end

      # Mock capability probes: with no machine to ask, these read the fixture the request would have been served from.
      #
      # @return [Boolean] would this host answer a management call
      def valid?
        !handle_mock_response(_method: 'get_vm_host').empty?
      rescue StandardError
        false
      end

      # True for every mocked client, because the mock dataset describes a clustered host.
      #
      # @return [Boolean] is this host joined to a failover cluster
      def supports_clusters?
        !handle_mock_response(_method: 'get_cluster').empty?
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
        requests.find { |_, k| k == method } || super
      end

      def self.method_defined?(method)
        Fog::Hyperv::Compute.requests.find { |_, k| k == method } || super
      end

      private

      def handle_mock_response(_method: nil, **args)
        # base_label is the bare method name on every supported Ruby; parsing the caller string broke on 3.4.
        _method ||= caller_locations(1, 1).first.base_label

        path = File.join File.dirname(__FILE__), 'compute', 'requests', 'mock_files', "#{_method}.json"
        raise Fog::Errors::MockNotImplemented, "No mocked data for #{path}" unless File.exist? path
        raise Fog::Errors::MockNotImplemented, 'Not implementing skipping of json' if args[:_skip_json]
        raise Fog::Errors::MockNotImplemented, 'Not implementing skipping of uncamelize' if args[:_skip_uncamelize]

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
