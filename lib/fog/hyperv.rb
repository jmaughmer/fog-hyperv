# frozen_string_literal: true

require 'fog/core'
require 'logging'

module Fog
  module Attributes
    autoload :Hypervdatetime, File.expand_path('hyperv/fog_extensions/attributes/datetime.rb', __dir__)
    autoload :Hypervenum, File.expand_path('hyperv/fog_extensions/attributes/enum.rb', __dir__)
    autoload :Hypervenumarray, File.expand_path('hyperv/fog_extensions/attributes/enumarray.rb', __dir__)
    autoload :HypervenumCast, File.expand_path('hyperv/fog_extensions/attributes/enum_cast.rb', __dir__)
    autoload :Hypervtimespan, File.expand_path('hyperv/fog_extensions/attributes/timespan.rb', __dir__)
  end

  module Hyperv
    require 'fog/hyperv/constants'
    require 'fog/hyperv/version'

    # The negotiate transport's HTTP layer logs every successful negotiation
    # at info level. The node is process-global, so it is silenced once at
    # load rather than re-silenced by every client construction.
    Logging.logger['WinRM::HTTP::HttpNegotiate'].level = :error

    extend Fog::Provider

    autoload :Compute, File.expand_path('hyperv/compute', __dir__)

    # A decoded row answers ONE hash or an array of them — PowerShell's single-object
    # JSON is a bare Hash, and Array() on a Hash produces key/value PAIRS, never rows.
    def self.wrap_rows(value)
      value.is_a?(Array) ? value : [value].compact
    end

    # The one reader of what a script printed: decodes and uncamelizes it. No message
    # and no cause quotes the output, because it can hold a secret.
    # @param blank what silence answers; it raises by default
    # @param shape +:object+ refuses everything but a single object
    def self.decode_json_body!(stdout, what, error_class: Fog::Hyperv::Errors::ServiceError, blank: :raise, shape: :any)
      body = stdout.to_s.strip
      if body.empty?
        return blank unless blank == :raise

        raise error_class, "#{what} answered nothing"
      end

      reply =
        begin
          uncamelize(Fog::JSON.decode(body))
        rescue StandardError
          raise error_class, "#{what} answered no decodable JSON", cause: nil
        end
      return reply if shape == :any || reply.is_a?(Hash)

      raise error_class, "#{what} answered no decodable JSON object"
    end

    module Errors
      # A general service error occurred
      class ServiceError < Fog::Errors::Error; end

      # A powershell call failed
      class PSError < ServiceError
        attr_reader :stdout, :stderr, :exitcode, :info, :message

        def initialize(output, info)
          @stdout = output.stdout
          @stderr = output.stderr
          @exitcode = output.exitcode
          @info = info
          extract_message

          super(@message)
        end

        private

        # rubocop:disable-next Naming/MemoizedInstanceVariableName -- Extracting message, not reading it
        def extract_message
          stderr = @stderr.to_s.split("\n").map(&:strip).reject(&:empty?)

          # Find a line ending in an error ID
          @message = stderr.find { |line| line =~ /\(0x[0-9a-f]+\)\.?$/ }
          # Find the last line that isn't include error class information
          @message ||= stderr.take_while { |line| !line.start_with? '+' }.last
          # A cmdlet finding nothing exits 1 with empty stderr, so fall back to
          # the exit code plus any stdout rather than a nil message.
          stdout = @stdout.to_s.lines.map(&:strip).reject(&:empty?).first(3)
          @message ||= [
            "PowerShell exited with code #{@exitcode} without an error message",
            ("writing to stdout instead: #{stdout.join ' '}" unless stdout.empty?)
          ].compact.join ', '
        end
      end

      # Raised when a clustered-role lookup is handed an identifier that cannot name one role (nil, empty, or the all-zeros GUID).
      class InvalidRoleIdentifier < ServiceError; end

      # Raised when the endpoint refuses an operation and says so: the SCVMM
      # management mode's refusal sentinel lands here, and the plugin maps it
      # to its own OperationRefused.
      class OperationRefused < ServiceError; end

      # Raised when a clustered-role read comes back in a shape this code refuses to interpret as "no role".
      class RoleReadUninterpretable < ServiceError; end

      # Raised when a cluster shared volume read comes back in a shape this code refuses to guess about.
      class ClusterCapacityUninterpretable < ServiceError; end

      # Raised when a path handed to a destructive request cannot name one exact location, client-side before any wire traffic.
      class InvalidDestructivePath < ServiceError; end

      # Raised when the contained file removal prints a verdict its own script cannot produce.
      class RemovalVerdictUninterpretable < ServiceError; end

      # Raised when fetch_url_to_path prints a byte-count verdict its own script cannot produce.
      class PullVerdictUninterpretable < ServiceError; end

      # Raised when host-shaped input carried something outside the host shape, client-side before any wire traffic.
      class InvalidHostInput < ServiceError; end

      # Raised when a recursive delete is refused before reaching the wire because the path is not safely this machine's own folder.
      class UnsafeDeletion < ServiceError; end

      # Raised when a disk delete would orphan child disks in a checkpoint (differencing) chain.
      class CheckpointChainRefused < ServiceError; end

      # Raised when a virtual hard drive's underlying file is deleted while its shared-disk state is not proven absent.
      class SharedDiskDeleteRefused < ServiceError; end

      # Raised when disk or configuration path parts cannot compose an absolute location, client-side before any wire traffic.
      class InvalidPlacementPath < ServiceError; end

      # Raised when a clustered-role write is asked about a machine the cluster answered is not clustered.
      class ClusterRoleNotFound < ServiceError; end

      # Raised when the cluster refuses a role property write, or the proof read-back disagrees with it.
      class RolePropertyWriteRefused < ServiceError; end
    end

    module Associations
      autoload :Collection, File.expand_path('hyperv/fog_extensions/associations/collection', __dir__)
    end

    module Utils
      # BootOrder lives in two files. An autoload would load only the first one, so both are
      # required here.
      require 'fog/hyperv/utils/boot_order_attach'
      autoload :ClusterAnswer, File.expand_path('hyperv/utils/cluster_answer', __dir__)
      autoload :ClusterCapacity, File.expand_path('hyperv/utils/cluster_capacity', __dir__)
      autoload :ClusterRole, File.expand_path('hyperv/utils/cluster_role', __dir__)
      autoload :ClusterRoleFailback, File.expand_path('hyperv/utils/cluster_role_failback', __dir__)
      autoload :ClusterRoleOwners, File.expand_path('hyperv/utils/cluster_role_owners', __dir__)
      autoload :ContainedPath, File.expand_path('hyperv/utils/contained_path', __dir__)
      autoload :DestructivePath, File.expand_path('hyperv/utils/destructive_path', __dir__)
      autoload :DisplaySummary, File.expand_path('hyperv/utils/display_summary', __dir__)
      autoload :DvdMedia, File.expand_path('hyperv/utils/dvd_media', __dir__)
      autoload :FilePull, File.expand_path('hyperv/utils/file_pull', __dir__)
      autoload :FolderProof, File.expand_path('hyperv/utils/folder_proof', __dir__)
      autoload :HostInput, File.expand_path('hyperv/utils/host_input', __dir__)
      autoload :NicConvert, File.expand_path('hyperv/utils/nic_convert', __dir__)
      autoload :Powershell, File.expand_path('hyperv/utils/powershell', __dir__)
      autoload :PsQuote, File.expand_path('hyperv/utils/ps_quote', __dir__)
      autoload :Scvmm, File.expand_path('hyperv/utils/scvmm', __dir__)
      autoload :ScvmmDevices, File.expand_path('hyperv/utils/scvmm_devices', __dir__)
      autoload :ScvmmMac, File.expand_path('hyperv/utils/scvmm_mac', __dir__)
      autoload :ScvmmVmSettings, File.expand_path('hyperv/utils/scvmm_vm_settings', __dir__)
      autoload :ScvmmFinish, File.expand_path('hyperv/utils/scvmm_finish', __dir__)
      autoload :SharedCache, File.expand_path('hyperv/utils/shared_cache', __dir__)
      autoload :VhdChildGuard, File.expand_path('hyperv/utils/vhd_child_guard', __dir__)
      autoload :VmCompound, File.expand_path('hyperv/utils/vm_compound', __dir__)
      autoload :Winrm, File.expand_path('hyperv/utils/winrm', __dir__)
      autoload :WinrmExecution, File.expand_path('hyperv/utils/winrm_execution', __dir__)
    end

    autoload :Collection, File.expand_path('hyperv/collection', __dir__)
    autoload :Model, File.expand_path('hyperv/model', __dir__)
    autoload :ModelExtends, File.expand_path('hyperv/model', __dir__)
    autoload :ModelIncludes, File.expand_path('hyperv/model', __dir__)

    # SCVMM-mode fields that exist on no direct WMI surface: never ride a
    # direct Hyper-V Select projection, where every name asks the host for a
    # property it does not have. A model whose SCVMM-only names collide with
    # another model's wire names declares its own SCVMM_ONLY_ATTRIBUTES.
    NON_WIRE_ATTRIBUTES = %i[
      placement_path allow_unverified_paths basename disk_type
      scvmm_id cloud_id cloud_name host_group_id host_cluster_name
      scvmm_job_id scvmm_status scvmm_planned_macs image_id guest_os_profile_id
      highly_available preferred_owners checkpoint_count
      vm_network_id vm_network_name vm_network_isolation_type
      vm_subnet_id vm_subnet_name
      logical_switch_id logical_switch_name
      port_classification_id port_classification_name
      mac_address_type mac_address_pool_id
      ipv4_address_type ipv4_address_pool_id ipv4_addresses
      ipv6_address_type ipv6_address_pool_id ipv6_addresses
      vlan_enabled vlan_id
    ].freeze

    service(:compute, 'Compute')

    # Convert a piece of data from being snake_case to being CamelCase
    def self.camelize(data)
      case data
      when Array
        data.collect { |d| camelize(d) }
      when Hash
        data.each_with_object({}) do |(k, v), hash|
          value = v
          value = camelize(v) if v.is_a?(Hash) || (v.is_a?(Array) && v.all?(Hash))
          hash[camelize(k)] = value
        end
      when Symbol
        camelize(data.to_s).to_sym
      when String
        data.split('_').collect(&:capitalize).join
      else
        data
      end
    end

    # Convert a piece of data from being CamelCase to being snake_case
    def self.uncamelize(data)
      case data
      when Array
        data.collect { |d| uncamelize(d) }
      when Hash
        data.each_with_object({}) do |(k, v), hash|
          value = v
          value = uncamelize(v) if v.is_a?(Hash) || (v.is_a?(Array) && v.all?(Hash))
          hash[uncamelize(k)] = value
        end
      when Symbol
        uncamelize(data.to_s).to_sym
      when String
        data.to_s
            .gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
            .gsub(/([a-z\d])([A-Z])/, '\1_\2')
            .tr('-', '_')
            .downcase.to_sym
      else
        data
      end
    end
  end
end
