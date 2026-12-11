# frozen_string_literal: true

module Fog::Hyperv
  # Expanded Fog::Collection with Hyper-V specific configuration
  class Collection < Fog::Collection
    # The SCVMM display summary answers the collection reads that have an
    # SCVMM counterpart — the direct requests dial a WinRM endpoint an SCVMM
    # client is not admitted to (the admission guard refuses), and the
    # machine's own row rides the same display read. Fail-open: an unanswered
    # display read answers empty, never dials.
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
      raise Fog::Errors::NotFound, e if e.message =~ /Hyper-V was unable to find|^No .* is found/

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
        _return_fields: model.attributes - Fog::Hyperv::NON_WIRE_ATTRIBUTES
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

    # The SCVMM-mode collection read: the display summary's section for this
    # collection's request, filtered the way a named get would be. nil answers
    # "not an SCVMM collection read" and the direct request runs.
    def scvmm_display_rows(filters)
      section = SCVMM_DISPLAY_SECTIONS[method]
      return nil unless section && @vm&.service&.scvmm?

      # The D3 wire identity: the VMId, or the SCVMM ID while unplaced. An
      # unsaved machine dials nothing — there is no identity to resolve.
      wire_id = @vm.id.to_s.strip.empty? ? @vm.scvmm_id : @vm.id
      return [] if wire_id.to_s.strip.empty?

      reply = begin
        @vm.service.get_scvmm_vm_display_summary(id: wire_id)
      rescue StandardError
        nil
      end
      rows = reply.nil? ? [] : Array(reply[section])
      filter_scvmm_rows(rows, filters)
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
