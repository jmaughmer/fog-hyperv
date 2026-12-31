# frozen_string_literal: true

module Fog::Hyperv
  # Expanded Fog::Collection with Hyper-V specific configuration
  class Collection < Fog::Collection
    # In SCVMM mode these collections are read from the display summary: an SCVMM client may not
    # use the direct requests. A failed read answers an empty list.
    SCVMM_DISPLAY_SECTIONS = {
      get_vm_network_adapter: :network_adapters,
      get_vm_hard_disk_drive: :hard_drives,
      get_vm_dvd_drive: :dvd_drives
    }.freeze

    # Define the service request that is used to retrieve data for this collection
    def self.get_method(method = nil)
      @get_method ||= method
    end

    # Add required attributes for retrieving data for this collection
    def self.requires(*attr)
      @requires ||= []
      @requires += attr if attr.any?
      @requires
    end

    def initialize(attributes = {})
      @vm = attributes.delete(:vm)
      @computer = attributes.delete(:computer)
      @network_adapter = attributes.delete(:network_adapter)
      @cluster = attributes.delete(:cluster)

      super
    end

    # Retrieve all instances for the collection
    def all(filters = {})
      requires(*self.class.requires)

      data = scvmm_display_rows(filters) || service.send(method, **search_attributes, **filters)
      data ||= []
      # Hyper-V will either return an array or a single value depending on the number of entries found
      data = [data].flatten
      return clone.load(data) if filters.any?

      load data
      @loaded = true
      self
    end

    # Get a specific instance in the collection
    def get(**filters)
      data = [scvmm_display_rows(filters) || service.send(method, **search_attributes, **filters)].flatten.first
      # An empty answer means the thing is not there. Passing it on to new merged nil
      # into the creation attributes, which is a TypeError out of what is really a
      # miss, and callers such as ForemanHyperv::Hyperv#destroy_vm already rescue
      # Fog::Errors::NotFound as the "it is gone" answer
      raise Fog::Errors::NotFound, "No #{model.name.split('::').last} matching #{filters.compact}" if data.nil?

      new data
    rescue Fog::Hyperv::Errors::PSError => e
      # A failed cmdlet exits 0 over the PowerShell remoting shell and 1 in a powershell.exe process.
      missing = [0, 1].include?(e.exitcode) && e.stderr.to_s.match?(/Hyper-V was unable to find|^No .* is found/)
      raise Fog::Errors::NotFound, e if missing

      raise
    end

    # Create a new instance in the collection
    def new(attributes = {})
      requires(*self.class.requires)

      attributes = attributes.attributes if attributes.is_a? Fog::Model
      super(creation_attributes.merge(attributes))
    end

    protected

    def search_attributes
      attributes.merge(
        _return_fields: model.wire_attributes
      )
    end

    def creation_attributes
      attributes.merge(
        {
          vm: @vm,
          computer: @computer,
          network_adapter: @network_adapter,
          cluster: @cluster
        }.compact
      )
    end

    private

    # The rows of this collection from the display summary, filtered like a named get. nil means
    # this is not an SCVMM collection, so the direct request runs.
    def scvmm_display_rows(filters)
      section = SCVMM_DISPLAY_SECTIONS[method]
      return nil unless section && @vm&.service&.scvmm?

      filter_scvmm_rows(@vm.scvmm_summary_rows(section), filters)
    end

    def filter_scvmm_rows(rows, filters)
      by_id = filters[:_by_id].to_s
      by_name = filters[:name].to_s
      return rows if by_id.empty? && by_name.empty?

      rows.select do |row|
        (by_id.empty? || row[:id].to_s.casecmp(by_id).zero?) &&
          (by_name.empty? || row[:name].to_s.casecmp(by_name).zero?)
      end
    end

    def method
      self.class.get_method
    end
  end
end
