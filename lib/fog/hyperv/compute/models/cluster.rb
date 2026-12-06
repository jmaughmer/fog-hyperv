# frozen_string_literal: true

class Fog::Hyperv::Compute
  # A cluster known to Hyper-V. Read-only and strictly informative.
  class Cluster < Fog::Hyperv::Model
    # @!attribute [r] id
    #   @return [String] the GUID of the cluster
    identity :id, type: :string

    # @!attribute [r] description
    #   @return [String] the description of the cluster
    attribute :description, type: :string
    # @!attribute [r] domain
    #   @return [String] the domain of the cluster
    attribute :domain, type: :string
    # @!attribute [r] name
    #   @return [String] the name of the cluster
    attribute :name, type: :string

    # @return [Array<ClusterNode>] the cluster's view of its nodes, down ones included.
    def nodes
      return [] unless persisted?

      requires :id
      service.cluster_nodes.all(id: id)
    end

    # @return [Array<ClusterSharedVolume>] this cluster's CSVs, where VM disks must live.
    def shared_volumes
      return [] unless persisted?

      requires :id
      service.cluster_shared_volumes.all(id: id)
    end

    # Reload the cluster information from Hyper-V
    def reload
      requires :id

      data = [service.get_cluster(id: id, _return_fields: self.class.attributes)].flatten.compact
      data = data.find { |cluster| cluster[:id] == id } || data.first
      return unless data

      merge_attributes(data)
    end
  end
end
