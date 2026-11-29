# frozen_string_literal: true

require 'fog/compute/models/server'

class Fog::Hyperv::Compute
  # rubocop:disable Metrics/ClassLength

  # A Hyper-V VM
  class Server < Fog::Compute::Server
    extend Fog::Hyperv::ModelExtends
    include Fog::Hyperv::ModelIncludes

    # The path shapes Windows treats as naming one exact location: a drive
    # letter with a root, or a UNC share. Anything else is resolved by
    # whatever consumes it — and the WinRM shell consumes a relative path
    # against its own working directory, measured C:\ on this fork.
    ABSOLUTE_PATH = %r{\A(?:\w:[\\/]|[\\/]{2}\w+[\\/])}i

    # rubocop:disable Layout/HashAlignment

    # VM runtime state
    #
    # @note Defined by Microsoft.HyperV.PowerShell.VMState
    VM_STATE_ENUM_VALUES = {
      Other:              1,
      Running:            2,
      Off:                3,
      Stopping:           4,
      Saved:              6,
      Paused:             9,
      Starting:           10,
      Reset:              11,
      Saving:             32_773,
      Pausing:            32_776,
      Resuming:           32_777,
      FastSaved:          32_779,
      FastSaving:         32_780,
      ForceShutdown:      32_781,
      ForceReboot:        32_782,
      Hibernated:         32_783,
      ComponentServicing: 32_784,
      RunningCritical:    32_785,
      OffCritical:        32_786,
      StoppingCritical:   32_787,
      SavedCritical:      32_788,
      PausedCritical:     32_789,
      StartingCritical:   32_790,
      ResetCritical:      32_791,
      SavingCritical:     32_792,
      PausingCritical:    32_793,
      ResumingCritical:   32_794,
      FastSavedCritical:  32_795,
      FastSavingCritical: 32_796
    }.freeze

    # VM object status
    #
    # @note Defined by Microsoft.HyperV.PowerShell.VMOperationalStatus
    VM_STATUS_ENUM_VALUES = {
      Ok:                        2,
      Degraded:                  3,
      PredictiveFailure:         5,
      InService:                 11,
      Dormant:                   15,
      SupportingEntityInError:   16,
      CreatingSnapshot:          32_768,
      ApplyingSnapshot:          32_769,
      DeletingSnapshot:          32_770,
      WaitingToStart:            32_771,
      MergingDisks:              32_772,
      ExportingVirtualMachine:   32_773,
      MigratingVirtualMachine:   32_774,
      BackingUpVirtualMachine:   32_776,
      ModifyingUpVirtualMachine: 32_777,
      StorageMigrationPhaseOne:  32_778,
      StorageMigrationPhaseTwo:  32_779,
      MigratingPlannedVm:        32_780,
      CheckingCompatibility:     32_781,
      ApplicationCriticalState:  32_782,
      CommunicationTimedOut:     32_783,
      CommunicationFailed:       32_784,
      NoIommu:                   32_785,
      NoIovSupportInNic:         32_786,
      SwitchNotInIovMode:        32_787,
      IovBlockedByPolicy:        32_788,
      IovNoAvailResources:       32_789,
      IovGuestDriversNeeded:     32_790,
      CriticalIoError:           32_795
    }.freeze

    # VM firmware generation - i.e. BIOS/UEFI
    VM_GENERATION_VALUES = {
      BIOS: 1,
      UEFI: 2
    }.freeze
    # rubocop:enable Layout/HashAlignment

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
    #   @return [Boolean,nil] the cluster flag the machine's own payload carried:
    #     the node that answered the read says this machine fails over (true), does
    #     not (false), or the read did not carry the field (nil — unknown, never
    #     coerced to false, because false is the answer that licenses disk removal).
    #   Zero wire on purpose: a listing walks this reader per machine, and a live
    #   role question per row is a WinRM storm. The live, classified question — did
    #   the cluster itself confirm a role, which a node's payload cannot say when
    #   its cluster service is down — lives on #cluster_role and #clustered?.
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
    #   @return [String] the absolute folder this machine's disks are built
    #     in — the placement decision's answer, such as a cluster shared
    #     volume's mount folder. When set it replaces the host's own disk
    #     root outright (the host is not even asked); a relative value is
    #     refused at use, not joined.
    attribute :placement_path, type: :string
    # @!attribute processor_count
    #   @return [Integer] the number of processors in the VM
    attribute :processor_count, type: :integer, default: 1
    # @!attribute [r] uptime
    #   @return [Time] the amount of time the VM has been online
    attribute :uptime, type: :hypervtimespan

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

    # @!attribute [r] security
    # @return [Security] UEFI security configuration, if #generation is +:UEFI+
    def security
      return unless persisted?

      requires :generation
      return unless generation == :UEFI
      # The read-back belongs to the first ask: tpm_enabled and tpm_enabled=
      # each walk through here, and without this return every one of them
      # opened a fresh shell for a security object this model already
      # carries. reload clears associations, so a reload re-asks.
      return associations[:security] if associations[:security]

      security = service.get_vm_security(
        computer_name: computer_name,
        vm_id: vm_id,

        _return_fields: Fog::Hyperv::Compute::Security.attributes
      )
      return unless security.is_a? Hash

      associations[:security] ||= Fog::Hyperv::Compute::Security.new(
        **security,

        vm: self,
        service: @service,
        computer: @computer,
        cluster: @cluster
      )
    end

    # @!attribute tpm_enabled
    # @return [Boolean] if a vTPM is enabled on the VM, only available if #generation is +:UEFI+
    def tpm_enabled
      security&.tpm_enabled
    end

    def tpm_enabled=(enabled)
      return unless security
      return if enabled == tpm_enabled

      security.tpm_enabled = enabled
      security.save
      enabled # rubocop:disable Lint/Void -- Needs to shadow the result of security.save
    end

    # Load the batched display read into the associations the VM show page
    # renders: the firmware of the machine's generation, its network adapters,
    # its hard drives, and the VHD behind every drive path — one shell in
    # place of one shell per section plus one per disk. It fails open: a read
    # that did not answer, or did not answer one section, leaves exactly that
    # section's lazy per-attribute read live, so the page degrades to what it
    # was before the batch existed rather than to a hole. The answers ride the
    # model's own association writers, so every later reader finds loaded
    # collections and dials nothing behind them.
    # @return [Boolean] whether the batch answered and was loaded
    def load_display_summary!
      return false unless persisted?

      reply = begin
        service.get_vm_display_summary(vm_id: vm_id, computer_name: computer_name, bios: generation == :BIOS)
      rescue StandardError
        nil
      end
      return false if reply.nil?

      load_display_firmware(reply[:firmware])
      self.network_adapters = Array(reply[:network_adapters]) if reply[:network_adapters]
      self.hard_drives = Array(reply[:hard_drives]) if reply[:hard_drives]
      load_display_vhds(reply[:vhds])
      true
    end

    # The first firmware row of the machine's own generation, hydrated through
    # the same construction the lazy #bios read uses. A section that answered
    # nil — or nothing — is left for the lazy read to answer.
    def load_display_firmware(rows)
      rows = [rows].flatten.compact
      return if rows.empty? || associations[:bios]

      klass = generation == :BIOS ? Fog::Hyperv::Compute::Bios : Fog::Hyperv::Compute::Firmware
      associations[:bios] = klass.new(**rows.first, vm: self, service: service, computer: @computer, cluster: @cluster)
    end

    # Each VHD row is pinned to the drive whose path the host opened it as
    # (the case-insensitive containment Hyper-V itself applies); drives with
    # no row — physical drives, or a VHD the batch could not open — keep the
    # lazy #vhd read, which is the same answer Get-VHD would have given.
    def load_display_vhds(rows)
      by_path = {}
      Array(rows).each { |row| by_path[row[:path].to_s.downcase] = row if row[:path] }
      return if by_path.empty?

      hard_drives.each do |hdd|
        row = by_path[hdd.path.to_s.downcase]
        next unless row

        hdd.vhd = Fog::Hyperv::Compute::Vhd.new(**row, service: service, computer_name: computer_name)
      end
    end

    # Start the VM
    def start
      requires :id

      service.start_vm(computer_name: computer_name, id: id)
      true
    end

    # Stop the VM
    # @param [Boolean] turn_off perform an instant power off instead of an ACPI shutdown
    def stop(turn_off: false)
      requires :id

      service.stop_vm(computer_name: computer_name, id: id, turn_off: turn_off)
      self.state = :Off
      true
    end

    # Suspend VM execution
    def suspend
      requires :id

      service.suspend_vm(computer_name: computer_name, id: id)
      true
    end

    # Resume suspended VM execution
    def resume
      requires :id

      service.resume_vm(computer_name: computer_name, id: id)
      true
    end

    # Hibernate the VM, i.e. save VM state to disk and turn it off
    def hibernate
      requires :id

      service.save_vm(computer_name: computer_name, id: id)
      true
    end

    # Restart the VM
    # @note This method will always cause a hard reset, i.e. power off and on without waiting for OS shutdown
    def restart
      requires :id

      service.restart_vm(computer_name: computer_name, id: id)
      true
    end
    alias reboot :restart

    # Update the VM object to the latest version
    def update_version
      requires :id

      service.update_vm(computer_name: computer_name, id: id)
      true
    end

    # Remove the VM object from Hyper-V
    # @param [Boolean] underlying remove the underlying configuration directory from disk
    #   on the Hyper-V host as well. FALSE by default (a keyword argument — the
    #   old positional form is what let callers pass a positional flag they
    #   read as "destroy" and got a recursive folder delete): unregistering a machine and
    #   emptying its folder are different promises, and the old code GUESSED the
    #   bigger one from a path suffix (C:\VMs\my-other-vm end_with? 'vm' — and then
    #   recursed). An opted-in caller gets verification instead of a guess.
    #
    # @note if the VM has VHDs, make sure to remove them first to not leave the VM data remaining on disk
    # @note underlying will remove the +full+ path of the VM, make sure this is what you want before using it
    def destroy(underlying: false)
      requires :id
      requires :path if underlying
      # The opt-in is verified, not trusted: the folder must END with this
      # machine's name as a whole path segment (the old suffix match let
      # C:\VMs\my-other-vm delete as "vm"), must not be a drive or CSV root,
      # and must hold this machine's own config files and no other machine's.
      # A folder the verify finds already absent leaves nothing to remove.
      folder_present = underlying && verify_underlying_deletable!
      stop turn_off: true if ready?

      service.remove_vm(computer_name: computer_name, id: id)
      service.remove_item(path: path, computer_name: computer_name, recurse: true) if folder_present
      true
    end

    # Create the VM object if it doesn't exist
    # @param [Symbol] boot_device the default boot device to configure the VM with, one of BOOT_DEVICE
    # @param [String] switch_name the name of a Switch to connect the VM to on creation
    # @option attrs [String] :path
    #   a custom path to store the VM configuration under - will use a subdir under the default config path if relative
    def create(boot_device: nil, switch_name: nil, **attrs)
      attrs[:no_vhd] = true unless attrs[:new_vhd_path]
      attrs[:path] = join_config_root(attrs[:path]) if attrs[:path]

      # Attributes that can't be set as part of the New-VM call
      post_create_attributes = {
        processor_count: processor_count > 1 ? processor_count : nil,
        notes: notes.nil? || notes == '' ? nil : notes
      }
      if dynamic_memory_enabled
        post_create_attributes.merge!(
          dynamic_memory_enabled: true,
          memory_minimum_bytes: memory_minimum,
          memory_maximum_bytes: memory_maximum
        )
      end
      post_create_attributes.compact!

      merge_attributes(
        service.new_vm(
          computer_name: computer_name,
          name: name,

          generation: generation_num,
          memory_startup_bytes: memory_startup,
          boot_device: boot_device,
          switch_name: switch_name,

          **attrs,

          _return_fields: self.class.attributes
        )
      )
      attributes.merge! post_create_attributes if post_create_attributes.any?
      save if dirty?

      # Save any associations that have been manually assigned before VM creation
      self.class.associations.each_key do |assoc|
        next unless associations.key? assoc

        associations[assoc].select do |obj|
          obj.computer_name = computer_name if obj.respond_to?(:computer_name=)
          obj.vm_id = id if obj.respond_to?(:vm_id=)

          obj.save if obj.dirty? || !obj.persisted?
          # The collection is :vhds and the object is obj: upstream spelled
          # both wrong, so this arm never ran and would have died on a bare
          # vhd. Fixed, it mirrors a pre-built disk into a hard-drive row
          # only when no such row exists yet.
          next if assoc != :vhds || hard_drives.any? { |hdd| hdd.path == obj.path }

          hard_drives.create(path: obj.path)
        end
        associations[assoc].clear
      end

      self
    end

    def update
      requires :id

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
          _return_fields: self.class.attributes
        )
      )
    end

    # @!attribute [r] cluster_role
    #   @return [ClusterVirtualMachineRole,nil] the clustered role this machine runs
    #     as, or nil when it has none — which covers a machine on clustered hardware
    #     that was never made highly available, and a machine on a stand-alone host,
    #     where there is no cluster to ask. Memoised, including the cluster's
    #     negative, because every later call is free once one has been made;
    #     #reload drops the memo so a model that survives a failover re-asks
    #     rather than repeats. The UNASKABLE state (no id, no cluster-speaking
    #     service) answers nil without memoising it — that nil was never the
    #     cluster's answer, and a model that later gains an id must be asked.
    #
    #   The lookup is by the machine's GUID, the way the plugin holds it: the role
    #     group's real name is the machine's name as the cluster knows it, which is
    #     not a name this side can construct (it has no local name source, and a
    #     rename silently changes it). An unclassifiable read error is deliberately
    #     not rescued here — "could not tell" must stay an error rather than read as
    #     "no role", because "no role" is the answer that licenses disk removal.
    def cluster_role
      return @cluster_role if instance_variable_defined?(:@cluster_role)

      unless cluster_queriable?
        # Nothing to ask about, or an endpoint that cannot answer cluster
        # questions at all — asking would raise before it ever reached a role.
        # The nil is NOT memoised: it is the answer to a question that was
        # never possible, not the cluster's answer, and a model that gains an
        # id (or a client whose gate opens) must be asked rather than repeat
        # it. The unaskable check itself costs no wire, so re-checking is free.
        return nil
      end

      @cluster_role = begin
        service.cluster_virtual_machine_roles.get(vm_id: id)
      rescue Fog::Errors::NotFound
        # The one miss answer that is safe to read as "no role": the read
        # request only lets NotFound through for identifiers the cluster
        # positively answered, and it re-raises everything else.
        nil
      end
    end

    # @!attribute [r] clustered?
    #   @return [Boolean] whether this machine fails over with the cluster
    def clustered?
      !cluster_role.nil?
    end

    # Whether the live cluster question (#cluster_role) can be asked at all: it
    # needs a machine id to ask about and a service that speaks clusters. A machine
    # with neither has no role to find, which is nil rather than an answer.
    # @return [Boolean]
    def cluster_queriable?
      !id.nil? && !(service.respond_to?(:supports_clusters?) && !service.supports_clusters?)
    end

    # @!attribute [r] owner_node
    #   @return [String] the node running this machine now. computer_name is the node
    #     the machine was read from, and that goes stale the moment a role moves: the
    #     machine is still the same GUID, it is just somewhere else. Anything that
    #     acts on the machine by pointing at a node — every run_cmd in this gem does,
    #     reload included — wants this rather than computer_name once a cluster is in
    #     play.
    def owner_node
      cluster_role&.owner_node || computer_name
    end

    # Reload the VM attributes from the Hyper-V server.
    #
    # A reload also drops the live role memo (#cluster_role): it is the
    # machine's answer, not the payload's, and a model held across a failover
    # must re-ask rather than repeat — the staleness #owner_node documents is
    # exactly what a memo that survived reload would reintroduce. It is dropped
    # BEFORE the read, so even a reload that finds nothing does not leave a
    # stale cluster answer standing. #is_clustered needs no dropping: it is the
    # payload, and the read replaces it.
    # #cluster — the association the collection handed the model when it
    # built it — is not one of these answers and survives by design: a
    # failover moves a role, not the cluster.
    # @return [self] if model successfully reloaded
    # @return [nil] only when the read SUCCEEDED and answered with nothing
    #   for this machine — an empty successful stdout is the read's one nil
    #   (run_cmdlist returns it before any decode). A read that goes wrong
    #   does not answer nil, it raises: a missing :id raises the
    #   ArgumentError fog-core's requires throws before a wire is dialled;
    #   a failed cmdlet raises Fog::Hyperv::Errors::PSError (run_cmdlist
    #   checks exitcode after every run, and $? whenever stderr carries a
    #   FullyQualifiedErrorId); and a transport that cannot carry the run
    #   at all raises its own error — the Errno:: family or winrm-gem
    #   errors, not PSError. reload carries no rescue, so whichever it is
    #   propagates untouched. The second @return line used to promise nil
    #   for "something went wrong"; no went-wrong path ever answered nil
    #   (FOG-33, the NIT-1 of the FOG-28 review).
    def reload
      requires :id

      remove_instance_variable(:@cluster_role) if instance_variable_defined?(:@cluster_role)
      # The security object is the machine's answer, not the payload's: a
      # reload re-asks, so the memo goes with the other remembered answers.
      associations.delete(:security)

      projection = self.class.attributes - Fog::Hyperv::NON_WIRE_ATTRIBUTES
      data = service.get_vm computer_name: computer_name, id: id, _return_fields: projection
      return unless data

      merge_attributes(data)
      @old = data

      self
    end

    # Build a path for where to store a VHD of a given name
    # @return [String] the absolute path for the VHD
    # @raise [Fog::Hyperv::Errors::InvalidPlacementPath] when neither a
    #   placement folder nor the host's disk root can compose an absolute
    #   path — a relative one would be resolved against the remote shell's
    #   working directory, not the machine's storage.
    def build_vhd_path(filename = nil)
      requires :name

      folder = placement_folder
      path =
        if folder
          [folder, filename].compact.join('\\')
        else
          disk_root = computer&.virtual_hard_disk_path
          if disk_root.nil? || disk_root.strip.empty?
            raise Fog::Hyperv::Errors::InvalidPlacementPath,
                  "Refusing to build a disk path for '#{name}': no placement folder was given and " \
                  "the hosting computer #{computer_name.inspect} answers no disk root to build under. " \
                  'The join would come out relative and the remote shell would resolve it against ' \
                  'its own working directory, not the machine.'
          end
          [disk_root, name, filename].compact.join('\\')
        end
      unless path =~ ABSOLUTE_PATH
        raise Fog::Hyperv::Errors::InvalidPlacementPath,
              "Refusing the relative disk path #{path.inspect} built for '#{name}': a relative path " \
              'is resolved against the remote shell\'s working directory, not the machine\'s storage.'
      end
      path
    end

    # Build a path for where to store configuration files
    # @return [String] the absolute path for the configuration store
    # @raise [Fog::Hyperv::Errors::InvalidPlacementPath] when the host
    #   answers no configuration root — same rule as #build_vhd_path.
    def build_config_path(subdir = nil)
      requires :name

      config_root = computer&.virtual_machine_path
      if config_root.nil? || config_root.strip.empty?
        raise Fog::Hyperv::Errors::InvalidPlacementPath,
              "Refusing to build a config path for '#{name}': the hosting computer " \
              "#{computer_name.inspect} answers no config root to build under."
      end
      [config_root, name, subdir].compact.join('\\')
    end

    # The machine's named placement folder, if the caller named one.
    # @return [String, nil] the placement folder when one was set
    # @raise [Fog::Hyperv::Errors::InvalidPlacementPath] when the folder
    #   given is not absolute.
    def placement_folder
      return nil if placement_path.nil? || placement_path.to_s.strip.empty?
      unless placement_path =~ ABSOLUTE_PATH
        raise Fog::Hyperv::Errors::InvalidPlacementPath,
              "Refusing to place '#{name}' in the relative folder #{placement_path.inspect}: a " \
              'placement folder must be absolute (a drive root or a UNC share); a relative one is ' \
              'resolved against the remote shell\'s working directory, not the machine\'s storage.'
      end
      placement_path
    end

    # The checks a recursing folder delete must pass before it is allowed
    # to recurse, and the one read they need: exists and contents in a
    # single script. Attribution is the plugin rule moved home — the folder
    # belongs to this machine only if it holds a .vmcx of THIS machine's
    # name or GUID and no config file of any other machine. Anything the
    # read cannot answer (error, shape fog does not know) refuses: the
    # caller licensed the delete, and no answer licenses it.
    # @return [Boolean] false only when the folder is already absent
    def verify_underlying_deletable!
      folder = path.to_s
      segment = folder.split(%r{[/\\]+}).last.to_s
      if segment.empty? || !segment.casecmp(attributes[:name].to_s).zero?
        raise Fog::Hyperv::Errors::UnsafeDeletion,
              "refusing to delete #{folder.inspect} as the config folder of #{attributes[:name].inspect}: " \
              'its last path segment is not the machine name'
      end
      if folder.match?(%r{\A[A-Za-z]:(?:[\\/][\\/]*)?\z}) || folder.match?(%r{\A[A-Za-z]:[\\/]+ClusterStorage[\\/]+[^\\/]+\z}i)
        raise Fog::Hyperv::Errors::UnsafeDeletion,
              "refusing to recurse into #{folder.inspect}: a drive root or cluster-shared-volume root " \
              'holds more machines than the one being destroyed'
      end

      quoted = Fog::Hyperv::Utils::PsQuote.quote(folder)
      # The read is RECURSIVE, with paths relative to the folder. The
      # measured modern Hyper-V default nests the config one level down —
      # folder\Virtual Machines\<GUID>.vmcx beside a <GUID> data directory —
      # and a top-level-only listing saw no config file of any machine, so
      # the proof refused the folder its own rules were written to license.
      script = "$fogPath = #{quoted}; " \
               "if (-not (Test-Path -LiteralPath $fogPath -PathType Container)) { 'ABSENT' } " \
               "else { 'NAMES:' + ((Get-ChildItem -LiteralPath $fogPath -Force -Recurse | " \
               "ForEach-Object { $_.FullName.Substring($fogPath.Length + 1) }) -join ';') }"
      # The node is named through the CALL's routing meta-argument, never as
      # a cmdlet argument: a raw script rendered with a loose ComputerName
      # binds that name to nothing and the measured node answers the proof
      # read with an empty stdout — no answer, which this rule refuses on.
      answer = service.run_cmd(script, _target_computer: computer_name, _skip_json: true).stdout.to_s.strip
      return false if answer == 'ABSENT'
      unless answer.start_with?('NAMES:')
        raise Fog::Hyperv::Errors::UnsafeDeletion,
              "refusing to delete #{folder.inspect}: the contents read answered #{answer[0, 60].inspect}, " \
              'not the shape this rule understands'
      end

      names = answer.delete_prefix('NAMES:').to_s.split(';').map { |n| n.strip.downcase }.reject(&:empty?)
      configs = names.select { |n| n.end_with?('.vmcx', '.vmrs') }
      attributed = [attributes[:id].to_s.downcase, attributes[:name].to_s.downcase]
      # Attribution reads the BASE name: the recursive listing hands back
      # relative paths, and the measured nesting (Virtual Machines\<id>.vmcx)
      # left every own config compared with its directory still on it —
      # each machine's own file read as another machine's. The split names
      # both separators by hand: this base runs on Linux, where a Windows
      # backslash is ordinary text and File.basename would swallow the whole
      # relative path as one name.
      config_base = lambda { |n| n.split(%r{[/\\]}).last.to_s.sub(/\.(?:vmcx|vmrs)\z/, '') }
      foreign = configs.reject { |n| attributed.include?(config_base.call(n)) }
      unless foreign.empty?
        raise Fog::Hyperv::Errors::UnsafeDeletion,
              "refusing to delete #{folder.inspect}: another machine's config file lives in it (#{foreign.first})"
      end
      unless configs.any? { |n| n.end_with?('.vmcx') && attributed.include?(config_base.call(n)) }
        raise Fog::Hyperv::Errors::UnsafeDeletion,
              "refusing to delete #{folder.inspect}: the folder holds no config file of this machine"
      end
      true
    end

    # Compose a caller-given configuration path onto the host's config root,
    # absolutely. An absolute path is already one exact location and rides
    # through untouched, without asking the host anything.
    # @return [String] the absolute path
    # @raise [Fog::Hyperv::Errors::InvalidPlacementPath] when the path is
    #   relative and the host answers no config root.
    def join_config_root(path)
      return path if path =~ ABSOLUTE_PATH

      config_root = computer&.virtual_machine_path
      if config_root.nil? || config_root.strip.empty?
        raise Fog::Hyperv::Errors::InvalidPlacementPath,
              "Refusing to resolve the relative config path #{path.inspect}: the hosting computer " \
              "#{computer_name.inspect} answers no config root to resolve it against."
      end
      [config_root, path].join('\\')
    end

    # Get the username of the main system account
    # @return [String] the system account username - usually "Administrator" or "root"
    def username
      @username || 'Administrator'
    end

    # @return [Boolean] if the VM is ready? (i.e. #state is +:Running+)
    def ready?
      state_num == 2
    end

    # @return [Array<String>] the MAC addresses of all attached network adapters
    def mac_addresses
      network_adapters.map(&:mac_address)
    end

    # @return [Array<String>] the IP addresses of all attached network adapters
    def ip_addresses
      network_adapters.map(&:ip_addresses).flatten
    end

    # @return [Array<String>] the public (not link-local) IP addresses of all attached network adapters
    def public_ip_addresses
      ip_addresses
        .map { |a| IPAddr.new a }
        .reject(&:link_local?)
        .map(&:to_s)
    end

    # @return [String,nil] the first public IP address of the VM - if any
    def public_ip_address
      public_ip_addresses.first
    end
  end
  # rubocop:enable Metrics/ClassLength
end
