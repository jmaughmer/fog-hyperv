# frozen_string_literal: true
# hygiene: size-exempt

require 'fog/compute/models/server'

class Fog::Hyperv::Compute
  # rubocop:disable Metrics/ClassLength

  # A Hyper-V VM
  class Server < Fog::Compute::Server
    extend Fog::Hyperv::ModelExtends
    include Fog::Hyperv::ModelIncludes

    # Path shapes Windows treats as one exact location: a rooted drive letter or a UNC share.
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

    # Load the batched display read into the VM show page's associations; fails open.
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
      # Keep state fresh so a following #destroy does not stop it twice.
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
    #   on the Hyper-V host as well. FALSE by default.
    #
    # @note if the VM has VHDs, make sure to remove them first to not leave the VM data remaining on disk
    # @note underlying will remove the +full+ path of the VM, make sure this is what you want before using it
    def destroy(underlying: false)
      requires :id
      requires :path if underlying
      # The opt-in is verified, not trusted: proof runs before anything mutates.
      folder_present = underlying && verify_underlying_deletable!
      stop turn_off: true if ready?

      service.remove_vm(computer_name: computer_name, id: id)
      service.remove_item(path: path, computer_name: computer_name, recurse: true) if folder_present
      true
    end

    # Remove the VM and everything the caller named in one script: stop-if-running,
    # unregister, the approved VHDs, and the verified folder when opted into.
    #
    # @param delete_vhd_paths [Array<String>] disk paths to delete after the unregister; a disk
    #   a child names, or whose folder holds a disk that cannot be read, is kept and logged,
    #   and so is the folder that holds it.
    # @param [Boolean] underlying also remove the verified configuration directory, same proof as {#destroy}.
    def teardown(delete_vhd_paths: [], underlying: false)
      requires :id
      requires :path if underlying

      vhd_paths = Array(delete_vhd_paths).map do |vhd_path|
        Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(vhd_path, :teardown, allow_unc: false)
      end
      folder_present = underlying && verify_underlying_deletable!

      out = service.run_cmd(
        teardown_script(vhd_paths, folder_present),
        _target_computer: computer_name,
        _skip_json: true
      )
      # The VM is already unregistered here, so a keep is reported, never raised:
      # the machine is gone either way, and re-running the teardown re-asks.
      out.stdout.to_s.lines.map(&:strip).select { |line| line.start_with?('KEPT-') }.each do |line|
        Fog::Logger.warning("teardown kept what it could not prove safe to delete: #{line}")
      end
      self.state = :Off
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
    #   @return [ClusterVirtualMachineRole,nil] the clustered role this machine runs as, or nil.
    #     Memoised (including the negative); #reload drops the memo. Only NotFound reads as "no role".
    def cluster_role
      return @cluster_role if instance_variable_defined?(:@cluster_role)

      # Unaskable: the nil is NOT memoised.
      return nil unless cluster_queriable?

      @cluster_role = begin
        service.cluster_virtual_machine_roles.get(vm_id: id)
      rescue Fog::Errors::NotFound
        nil
      end
    end

    # @!attribute [r] clustered?
    #   @return [Boolean] whether this machine fails over with the cluster
    def clustered?
      !cluster_role.nil?
    end

    # @!attribute [r] owner_node
    #   @return [String] the node running this machine now; #computer_name goes stale when a role moves.
    def owner_node
      cluster_role&.owner_node || computer_name
    end

    # Reload the VM attributes from the Hyper-V server, dropping the role and security memos first.
    # @return [self] if model successfully reloaded
    # @return [nil] only when the read SUCCEEDED and answered with nothing; a read that goes wrong raises.
    def reload
      requires :id

      remove_instance_variable(:@cluster_role) if instance_variable_defined?(:@cluster_role)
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
    #   path.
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

      config_root = config_root!("Refusing to build a config path for '#{name}'")
      [config_root, name, subdir].compact.join('\\')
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

    private

    # The one script #teardown runs: stop unless Off, unregister, delete approved disks,
    # then the verified folder. A disk that cannot be proven childless is kept, and
    # so is the folder that holds it.
    def teardown_script(vhd_paths, folder_present)
      lines = [
        "$fogVm = Get-VM -Id '#{Fog::Hyperv::Utils::PsQuote.escape(id)}'",
        "if ($fogVm.State -ne 'Off') { Stop-VM -VM $fogVm -TurnOff -Force }",
        'Remove-VM -VM $fogVm -Force',
        '$fogKept = $false'
      ]
      vhd_paths.each do |vhd_path|
        lines += [
          "$fogTarget = '#{Fog::Hyperv::Utils::PsQuote.escape(vhd_path)}'",
          'if (Test-Path -LiteralPath $fogTarget) {',
          '$fogDir = [System.IO.Path]::GetDirectoryName($fogTarget)',
          Fog::Hyperv::Utils::VhdChildGuard.scan_half,
          "if ($fogKids.Count -gt 0) { $fogKept = $true; Write-Output ('KEPT-CHAIN ' + $fogTarget) }",
          "elseif ($fogUnread.Count -gt 0) { $fogKept = $true; " \
          "Write-Output ('KEPT-UNREADABLE ' + $fogTarget + ' :: ' + ($fogUnread -join '; ')) }",
          'else { Remove-Item -LiteralPath $fogTarget -Force }',
          '}'
        ]
      end
      if folder_present
        folder = Fog::Hyperv::Utils::PsQuote.escape(path)
        lines << "if ($fogKept) { Write-Output 'KEPT-FOLDER #{folder}' } " \
                 "else { Remove-Item -LiteralPath '#{folder}' -Recurse -Force }"
      end
      lines.join("\n")
    end

    # The first firmware row of the machine's own generation; a nil section stays lazy.
    def load_display_firmware(rows)
      rows = [rows].flatten.compact
      return if rows.empty? || associations[:bios]

      klass = generation == :BIOS ? Fog::Hyperv::Compute::Bios : Fog::Hyperv::Compute::Firmware
      associations[:bios] = klass.new(**rows.first, vm: self, service: service, computer: @computer, cluster: @cluster)
    end

    # Pin each VHD row to the drive whose path the host opened it as; others stay lazy.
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

    # Whether the live cluster question (#cluster_role) can be asked at all.
    # @return [Boolean]
    def cluster_queriable?
      !id.nil? && !(service.respond_to?(:supports_clusters?) && !service.supports_clusters?)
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

    # Delegated folder-delete proof via Fog::Hyperv::Utils::FolderProof.
    # @return [Boolean] false only when the folder is already absent
    def verify_underlying_deletable!
      Fog::Hyperv::Utils::FolderProof.verify_deletable!(
        service: service,
        folder: path.to_s,
        name: attributes[:name],
        id: attributes[:id],
        computer_name: computer_name
      )
    end

    # Compose a caller-given configuration path onto the host's config root, absolutely.
    # @return [String] the absolute path
    # @raise [Fog::Hyperv::Errors::InvalidPlacementPath] when the path is
    #   relative and the host answers no config root.
    def join_config_root(path)
      return path if path =~ ABSOLUTE_PATH

      config_root = config_root!("Refusing to resolve the relative config path #{path.inspect}")
      [config_root, path].join('\\')
    end

    # The host's configuration root, refused rather than joined when the host answers none.
    # @param [String] context_message what was being built, for the refusal
    # @return [String] the config root
    # @raise [Fog::Hyperv::Errors::InvalidPlacementPath] when there is no root
    def config_root!(context_message)
      config_root = computer&.virtual_machine_path
      if config_root.nil? || config_root.strip.empty?
        raise Fog::Hyperv::Errors::InvalidPlacementPath,
              "#{context_message}: the hosting computer #{computer_name.inspect} answers no config root."
      end
      config_root
    end
  end
  # rubocop:enable Metrics/ClassLength
end
