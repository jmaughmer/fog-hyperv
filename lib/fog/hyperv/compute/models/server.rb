# frozen_string_literal: true

require 'fog/compute/models/server'
require 'fog/hyperv/compute/models/server_cluster'
require 'fog/hyperv/compute/models/server_display'
require 'fog/hyperv/compute/models/server_paths'
require 'fog/hyperv/compute/models/server_removal'
require 'fog/hyperv/compute/models/server_security'
require 'fog/hyperv/compute/models/server_scvmm'

class Fog::Hyperv::Compute
  # A Hyper-V VM
  class Server < Fog::Compute::Server
    extend Fog::Hyperv::ModelExtends
    include Fog::Hyperv::ModelIncludes
    include Fog::Hyperv::Compute::ServerCluster
    include Fog::Hyperv::Compute::ServerDisplay
    include Fog::Hyperv::Compute::ServerPaths
    include Fog::Hyperv::Compute::ServerRemoval
    prepend Fog::Hyperv::Compute::ServerSecurity
    include Fog::Hyperv::Compute::ServerScvmm

    # TPM is projected only by SCVMM; direct mode reads it through ServerSecurity.
    SCVMM_ONLY_ATTRIBUTES = %i[tpm_enabled].freeze

    # The wire enums the attribute declarations below read at class-definition
    # time; the constants live ON Server, so the file is required from inside
    # the body (it reopens this class — loading it earlier would create Server
    # without its superclass).
    require 'fog/hyperv/compute/models/server/values'

    # @!attribute [r] id
    #   @return [String] the GUID of the VM
    identity :id
    alias vm_id :id

    # @!attribute [r] computer_name
    #   @return [String] the name of the host running the VM
    attribute :computer_name

    # @!attribute name
    #   @return [String] the name of the VM
    attribute :name
    alias vm_name :name
    # @!attribute [r] creation_time
    #   @return [Time] the time the VM was created
    attribute :creation_time, type: :hypervdatetime
    # @!attribute dynamic_memory_enabled
    #   @return [Boolean] if memory is dynamically handled - sliding between #memory_minimum and #memory_maximum
    attribute :dynamic_memory_enabled, type: :boolean, default: false
    # @!attribute [r] generation
    #   @return [Symbol] the VM firmware generation
    attribute :generation, type: :hypervenum, values: VM_GENERATION_VALUES, default: :UEFI
    # @!attribute [r] is_clustered
    #   @return [Boolean,nil] the cluster flag from the payload; nil means the field was absent (unknown).
    attribute :is_clustered, type: :boolean
    # @!attribute [r] state
    #   @return [Symbol] the state of the VM
    #   @see VM_STATE_ENUM_VALUES
    attribute :state, type: :hypervenum, values: VM_STATE_ENUM_VALUES
    # @!attribute [r] primary_operational_status
    #   @return [Symbol] the primary status of the VM
    #   @see VM_STATUS_ENUM_VALUES
    attribute :primary_operational_status, type: :hypervenum, values: VM_STATUS_ENUM_VALUES
    # @!attribute [r] secondary_operational_status
    #   @return [Symbol] the secondary status of the VM
    #   @see VM_STATUS_ENUM_VALUES
    attribute :secondary_operational_status, type: :hypervenum, values: VM_STATUS_ENUM_VALUES
    # @!attribute [r] memory_assigned
    #   @return [Integer] the memory assigned to the VM on startup
    attribute :memory_assigned, type: :integer
    # @!attribute memory_maximum
    #   @return [Integer] the maximum amount of memory the VM can assign when #dynamic_memory_enabled
    attribute :memory_maximum, type: :integer, default: 17_179_869_184
    # @!attribute memory_minimum
    #   @return [Integer] the minimum amount of memory the VM can assign when #dynamic_memory_enabled
    attribute :memory_minimum, type: :integer, default: 536_870_912
    # @!attribute memory_startup
    #   @return [Integer] the starting amount of memory the VM will be assigned
    attribute :memory_startup, type: :integer, default: 536_870_912
    # @!attribute notes
    #   @return [String] user-specified notes for the VM
    attribute :notes, type: :string
    # @!attribute path
    #   @return [String] the path on disk where the VM configuration is stored
    attribute :path, type: :string
    # @!attribute placement_path
    #   @return [String] the absolute folder this machine's disks are built in; replaces the host disk root.
    attribute :placement_path, type: :string
    # @!attribute processor_count
    #   @return [Integer] the number of processors in the VM
    attribute :processor_count, type: :integer, default: 1
    # @!attribute [r] uptime
    #   @return [Time] the amount of time the VM has been online
    attribute :uptime, type: :hypervtimespan

    # What SCVMM knows about the machine. #id is the Hyper-V machine id, scvmm_id the id in the
    # SCVMM database; the job fields describe a create that still runs.
    # @!attribute [r] scvmm_id
    #   @return [String,nil] the SCVMM database ID of the machine
    attribute :scvmm_id
    # @!attribute cloud_id
    #   @return [String,nil] the SCVMM cloud the machine belongs to
    attribute :cloud_id
    # @!attribute cloud_name
    #   @return [String,nil] the SCVMM cloud's name
    attribute :cloud_name
    # @!attribute host_group_id
    #   @return [String,nil] the SCVMM host group scoping the machine's hosts
    attribute :host_group_id
    # @!attribute [r] host_cluster_name
    #   @return [String,nil] the failover cluster hosting the machine
    attribute :host_cluster_name
    # @!attribute [r] scvmm_job_id
    #   @return [String,nil] the SCVMM job of the machine's create or move
    attribute :scvmm_job_id
    # @!attribute [r] scvmm_status
    #   @return [String,nil] the SCVMM status of the machine's last job
    attribute :scvmm_status
    # @!attribute [r] scvmm_planned_macs
    #   @return [Array<Hash>,nil] the static MACs the create picked or carried, one row per NIC child
    attribute :scvmm_planned_macs
    # @!attribute highly_available
    #   @return [Boolean,nil] the machine's HA state (the same wire fact as #is_clustered)
    attribute :highly_available, type: :boolean
    attribute :tpm_enabled, type: :boolean
    # @!attribute [r] preferred_owners
    #   @return [Array<String>,nil] the cluster preferred owners, failover order kept
    attribute :preferred_owners
    # @!attribute [r] checkpoint_count
    #   @return [Integer,nil] the display read's checkpoint count; nil when that leg failed
    attribute :checkpoint_count

    # @!attribute com_ports
    #   @return [Array<ComPort>] the COM ports on the VM
    collection :com_ports
    # @!attribute dvd_drives
    #   @return [Array<DvdDrive>] the DVD drives on the VM
    collection :dvd_drives
    # @!attribute floppy_drives
    #   @note only supported on #generation +:BIOS+
    #   @return [Array<FloppyDrive>] the floppy drives on the VM
    collection :floppy_drives
    # @!attribute hard_drives
    #   @return [Array<HardDrive>] the hard drives on the VM
    collection :hard_drives
    # @!attribute integration_services
    #   @return [Array<IntegrationService>] the integration services on the VM
    collection :integration_services
    # @!attribute network_adapters
    #   @return [Array<NetworkAdapter>] the network adapters on the VM
    collection :network_adapters
    # @!attribute vhds
    #   @return [Array<Vhd>] the VHD images in use by the VM
    collection :vhds

    has_one :bios, :bios
    has_one :security, :security

    def initialize(attrs = {})
      @cluster = attrs.delete :cluster
      @computer = attrs.delete :computer

      super
    end

    # @!attribute [r] bios
    # @return [Bios,Firmware] BIOS/UEFI configuration depending on generation
    def bios
      # A direct-mode read: in SCVMM mode the VMM server answers the machine.
      refuse_scvmm_mode! 'the BIOS/firmware association'
      associations[:bios] ||= begin
        requires :generation, :id
        if generation == :BIOS
          klass = Fog::Hyperv::Compute::Bios
          method = :get_vm_bios
        else
          klass = Fog::Hyperv::Compute::Firmware
          method = :get_vm_firmware
        end

        klass.new(
          **service.public_send(
            method,
            computer_name: computer_name,
            vm_id: vm_id,
            _return_fields: klass.attributes
          ),
          vm: self,
          service: @service,
          computer: @computer,
          cluster: @cluster
        )
      end
    end
    alias firmware :bios

    def start
      require_machine_id

      service.start_vm(computer_name: computer_name, id: machine_id, scvmm_id: scvmm_id)
      true
    end

    # @param [Boolean] turn_off perform an instant power off instead of an ACPI shutdown
    def stop(turn_off: false)
      require_machine_id

      service.stop_vm(computer_name: computer_name, id: machine_id, scvmm_id: scvmm_id, turn_off: turn_off)
      # Keep state fresh so a following #destroy does not stop it twice.
      self.state = :Off
      true
    end

    # @note This method will always cause a hard reset, i.e. power off and on without waiting for OS shutdown
    def restart
      require_machine_id

      service.restart_vm(computer_name: computer_name, id: machine_id, scvmm_id: scvmm_id)
      true
    end
    alias reset :restart

    # Restart through the operating system of the machine; its data is written first.
    def reboot
      require_machine_id

      service.restart_vm(computer_name: computer_name, id: machine_id, scvmm_id: scvmm_id, type: :Reboot)
      true
    end

    def poweroff
      stop(turn_off: true)
    end

    # Create the VM object if it doesn't exist
    # @param [Symbol] boot_device the default boot device to configure the VM with, one of BOOT_DEVICE
    # @param [String] switch_name the name of a Switch to connect the VM to on creation
    # @option attrs [String] :path
    #   a custom path to store the VM configuration under - will use a subdir under the default config path if relative
    def create(boot_device: nil, switch_name: nil, **attrs)
      raise Fog::Hyperv::Errors::OperationRefused, 'use service.new_scvmm_vm in SCVMM mode' if service.scvmm?

      attrs[:no_vhd] = true unless attrs[:new_vhd_path]
      attrs[:path] = join_config_root(attrs[:path]) if attrs[:path]

      # Attributes that can't be set as part of the New-VM call
      post_create_attributes = create_post_attributes

      merge_attributes(
        service.new_vm(
          computer_name: computer_name,
          name: name,

          generation: generation_num,
          memory_startup_bytes: memory_startup,
          boot_device: boot_device,
          switch_name: switch_name,

          **attrs,

          _return_fields: self.class.wire_attributes
        )
      )
      attributes.merge! post_create_attributes if post_create_attributes.any?
      save if dirty?

      # Save any associations that have been manually assigned before VM creation
      self.class.associations.each_key do |assoc|
        # A has_one association holds a model, not a collection: there is
        # nothing to iterate and no row to mirror.
        next unless associations.key?(assoc) && associations[assoc].respond_to?(:select)

        associations[assoc].each do |obj|
          obj.computer_name = computer_name if obj.respond_to?(:computer_name=)
          obj.vm_id = id if obj.respond_to?(:vm_id=)

          obj.save if obj.dirty? || !obj.persisted?
          # Mirror a pre-built VHD into a hard-drive row only when no such row exists yet.
          next if assoc != :vhds || hard_drives.any? { |hdd| hdd.path == obj.path }

          hard_drives.create(path: obj.path)
        end
        associations[assoc].clear
      end

      self
    end

    def update
      requires :id
      raise Fog::Hyperv::Errors::OperationRefused, 'use service.set_scvmm_vm in SCVMM mode' if service.scvmm?

      changes = {
        processor_count: changed!(:processor_count),
        memory_startup_bytes: changed!(:memory_startup),
        new_vm_name: changed!(:name)
      }.compact
      if dynamic_memory_enabled
        changes[:dynamic_memory] = true if changed?(:dynamic_memory_enabled)
        changes[:memory_minimum_bytes] = memory_minimum if changed?(:dynamic_memory_enabled, :memory_minimum)
        changes[:memory_maximum_bytes] = memory_maximum if changed?(:dynamic_memory_enabled, :memory_maximum)
      elsif changed?(:dynamic_memory_enabled)
        changes[:static_memory] = true
      end
      changes.compact!

      changes[:notes] = notes || '' if changed? :notes
      return self unless changes.any?

      merge_attributes(
        service.set_vm(
          computer_name: old.computer_name,
          id: old.id,

          **changes,

          _always_include: changes.keys,
          _return_fields: self.class.wire_attributes
        )
      )
    end

    # Reload the VM attributes from the Hyper-V server, dropping the role and display state first.
    # @return [self] if model successfully reloaded
    # @return [nil] only when the read SUCCEEDED and answered with nothing; a read that goes wrong raises.
    def reload
      require_machine_id

      return scvmm_reload if service.scvmm?

      reset_display_summary!

      # The role memo belongs to the cluster concern (ServerCluster#cluster_role).
      remove_instance_variable(:@cluster_role) if instance_variable_defined?(:@cluster_role)
      projection = self.class.wire_attributes
      data = service.get_vm computer_name: computer_name, id: id, _return_fields: projection
      return unless data

      merge_attributes(data)

      self
    end

    # @return [Boolean] if the VM is ready? (i.e. #state is +:Running+)
    def ready?
      state_num == 2
    end

    private

    # SCVMM knows a machine that is not on a host yet only by its own id.
    def require_machine_id
      service.scvmm? ? requires_one(:id, :scvmm_id) : requires(:id)
    end

    def machine_id
      id.to_s.strip.empty? && service.scvmm? ? scvmm_id : id
    end

    # The attributes that New-VM does not accept. They are saved after the create.
    def create_post_attributes
      post = {
        processor_count: processor_count > 1 ? processor_count : nil,
        notes: notes.nil? || notes == '' ? nil : notes
      }
      if dynamic_memory_enabled
        post.merge!(dynamic_memory_enabled: true, memory_minimum: memory_minimum,
                    memory_maximum: memory_maximum)
      end
      post.compact
    end
  end
end
