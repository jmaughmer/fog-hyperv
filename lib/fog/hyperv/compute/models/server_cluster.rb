# frozen_string_literal: true

module Fog
  module Hyperv
    class Compute
      # The live cluster questions a machine can ask: which role it runs as
      # (memoised, including the negative), whether it fails over with the
      # cluster, and which node owns it now.
      module ServerCluster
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

        private

        # Whether the live cluster question (#cluster_role) can be asked at all.
        # SCVMM mode never asks: the live Hyper-V cluster query dials an
        # endpoint the SCVMM client is not admitted to (B4.12(a)).
        # @return [Boolean]
        def cluster_queriable?
          return false if service.scvmm?

          !id.nil? && (service.supports_clusters? || false)
        end
      end
    end
  end
end
