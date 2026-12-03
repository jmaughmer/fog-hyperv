# frozen_string_literal: true

class Fog::Hyperv::Compute
  # A node of a failover cluster: one of the machines that host its virtual machines.
  class ClusterNode < Fog::Hyperv::Model
    # @!attribute [r] name
    #   @return [String] the node's name, as the cluster knows it
    identity :name

    # @!attribute [r] state
    #   @return [Integer] the node's state as the cmdlet reports it (0 is up)
    attribute :state, type: :integer
    # @!attribute [r] node_instance_id
    #   @return [String] the cluster's GUID for this node
    attribute :node_instance_id
    # @!attribute [r] build_number
    #   @return [Integer] the Windows build the node runs
    attribute :build_number, type: :integer
    # @!attribute [r] drain_status
    #   @return [Integer] whether the node is being drained of its roles
    attribute :drain_status, type: :integer
    # @!attribute [r] dynamic_weight
    #   @return [Integer] the node's vote in quorum
    attribute :dynamic_weight, type: :integer

    # The matching Host. Raises Fog::Errors::NotFound if the node is unreachable over WinRM.
    def host
      service.hosts.get(name)
    end
  end
end
