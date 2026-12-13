# frozen_string_literal: true

require 'fog/hyperv/model'

class Fog::Hyperv::Compute
  # A hard drive attached to a VM
  class HardDrive < Fog::Hyperv::Model
    # The drive geometry only the SCVMM disk-adapter surface answers: the
    # direct WMI surface identifies the drive by path and controller, never
    # by bus/lun coordinates or a byte size. Declared per class — `size` is
    # another model's wire name (the shared-volume capacity), so a flat
    # global list would drop it from those projections too.
    SCVMM_ONLY_ATTRIBUTES = %i[bus lun size].freeze

    # @!attribute [r] id
    #   @return [String] the GUID of this hard drive
    identity :id

    # @!attribute [r] computer_name
    #   @return [String] the name of the computer running the VM that this hard drive is attached to
    attribute :computer_name
    # @!attribute [r] vm_id
    #   @return [String] the GUID of the VM this hard drive is attached to
    attribute :vm_id

    # @!attribute controller_location
    #   @return [String] the controller location this hard drive is attached to
    attribute :controller_location
    # @!attribute controller_number
    #   @return [Integer] the controller number this hard drive is attached to
    attribute :controller_number, type: :integer
    # @!attribute [r] controller_type
    #   @return [:IDE, :SCSI] the controller type this hard drive is attached to
    attribute :controller_type, type: :hypervenum, values: %i[IDE SCSI]
    # @!attribute disk
    #   @return [Object] the attached physical disk
    attribute :disk

    # @!attribute maximum_iops
    #   @return [Integer] the maximum number of IOPS allocated for this hard drive
    attribute :maximum_iops, type: :integer
    # @!attribute minimum_iops
    #   @return [Integer] the minimum number of IOPS allocated for this hard drive
    attribute :minimum_iops, type: :integer
    # @!attribute bus
    #   @return [Integer,nil] the controller bus the disk answers on; the direct
    #     host cmdlets carry controller_location/controller_number instead
    attribute :bus, type: :integer
    # @!attribute lun
    #   @return [Integer,nil] the LUN the disk answers on, same boundary as #bus
    attribute :lun, type: :integer
    # @!attribute size
    #   @return [Integer,nil] the disk's size in bytes as its source answers it
    attribute :size, type: :integer
    # @!attribute [r] name
    #   @return [String] the name of this hard drive
    attribute :name
    # @!attribute path
    #   @return [String] the path to the VHD file for this hard drive
    attribute :path
    # @!attribute pool_name
    #   @return [String] the name of the pool storing this hard drive's image
    attribute :pool_name
    # @!attribute support_persistent_reservations
    #   @return [Boolean,nil] if the underlying hard drive supports SCSI
    #     persistent reservations. This should be set when multiple VMs share
    #     the same underlying disk. nil means the drive was never read through
    #     the property — which destroy treats as unproven, not as absent.
    attribute :support_persistent_reservations, type: :boolean

    attribute :allow_unverified_paths, type: :boolean

    has_one :vhd, :vhds

    def initialize(attributes = {})
      vhd = attributes[:vhd]
      attributes[:path] ||= vhd&.path

      super
    end

    # @!attribute vhd
    # @return [Vhd,nil] the VHD that is attached to this hard drive
    def vhd
      return associations[:vhd] if associations[:vhd]
      return unless path

      associations[:vhd] = (vm || service).vhds.get(path, computer_name: computer_name)
    end

    def vhd=(new_vhd)
      raise ArgumentError, 'Must be a VHD' unless new_vhd.nil? || new_vhd.is_a?(Vhd)

      attributes[:path] = new_vhd&.path
      associations[:vhd] = new_vhd
    end

    # @return [Boolean] does the hard drive have a VHD attached?
    def vhd?
      !vhd.nil?
    end

    # @!attribute [r] size_bytes
    # @return [Integer,nil] the size of the underlying VHD if any
    def size_bytes
      vhd&.size
    end

    def create
      requires :vm_id
      requires_one :controller_location, :controller_number, :controller_type, :path

      if associations[:vhd]
        vhd.save if !vhd.persisted? || vhd.dirty?
        attributes[:path] ||= vhd.path
      end

      merge_attributes(
        service.add_vm_hard_disk_drive(
          **attributes.slice(
            :computer_name,
            :vm_id,
            :allow_unverified_paths,
            :controller_location,
            :controller_number,
            :controller_type,
            :maximum_iops,
            :minimum_iops,
            :path
          ),
          resource_pool_name: pool_name,

          _return_fields: self.class.attributes - %i[allow_unverified_paths]
        )
      )
    end

    def update
      requires :id, :vm_id

      changes = {
        maximum_iops: changed!(:maximum_iops),
        minimum_iops: changed!(:minimum_iops),
        resource_pool_name: changed!(:pool_name),
        support_persistent_reservations: changed!(:support_persistent_reservations),
        to_controller_location: changed!(:controller_location),
        to_controller_number: changed!(:controller_number),
        to_controller_type: changed!(:controller_type)
      }.compact
      changes[:path] = path if changed?(:path)
      # The merge below re-anchors @old, so changed?(:path) is false by the
      # end of this method — the capture is the only honest signal.
      path_changed = changed?(:path)

      # An unpersisted Vhd must exist on disk BEFORE Set-VMHardDiskDrive
      # points the machine at it (create saves the vhd first; update does too).
      associations[:vhd].save if associations[:vhd] && (!associations[:vhd].persisted? || associations[:vhd].dirty?)

      if changes.any?
        merge_attributes(
          service.set_vm_hard_disk_drive(
            computer_name: old.computer_name,
            vm_id: old.vm_id,
            id: old.id,

            **changes,
            allow_unverified_paths: allow_unverified_paths,

            _always_include: changes.keys,
            _return_fields: self.class.attributes - %i[allow_unverified_paths]
          )
        )
      end

      # A path change leaves the old association behind — unless the vhd now
      # IS the disk the path names.
      associations[:vhd] = nil if path_changed && associations[:vhd]&.path != path

      self
    end

    def reload
      requires :id, :vm_id

      data = service.get_vm_hard_disk_drive(
        computer_name: computer_name,
        vm_id: vm_id,
        id: id,

        _return_fields: self.class.attributes - %i[allow_unverified_paths]
      )
      return unless data

      merge_attributes(data)
    end

    def destroy(underlying: false)
      return unless persisted?

      requires :id, :vm_id

      # The refusal precedes every mutation, including the detach below: a
      # caller who cannot get the file must not find the drive gone from the
      # machine's configuration either. Detaching without the file destroys
      # nothing, so it stays open with the flag unread; claiming the file is
      # unshared is a separate claim, and only exactly false makes it.
      if underlying && support_persistent_reservations != false
        raise Fog::Hyperv::Errors::SharedDiskDeleteRefused,
              'destroy(underlying: true) refuses a drive whose support_persistent_reservations ' \
              "reads #{support_persistent_reservations.inspect}: true means several machines share this " \
              'disk and deleting the file destroys a disk another running machine is reading, and nil ' \
              'means the sharing state was never read, which is not a proof it is absent'
      end

      service.remove_vm_hard_disk_drive computer_name: computer_name, vm_id: vm_id, id: id
      vhd.destroy if underlying && vhd?
      true
    end
  end
end
