# frozen_string_literal: true

class Fog::Hyperv::Compute
  # A Cluster Shared Volume: storage every cluster node can read and write at
  # once, and the only place a clustered virtual machine's disks may live.
  class ClusterSharedVolume < Fog::Hyperv::Model
    # The cluster's name for the volume, "Cluster Volume1"
    identity :name

    # Projected volume fields, passed through uninterpreted except: state is 2
    # (Online) / 3 (Offline); volume_path survives only when the mount directory
    # exists on the dialled node; shared_volume_info_count is refused unless 0/1.
    attribute :id
    attribute :state
    attribute :owner_node
    attribute :volume_path
    attribute :shared_volume_info_count
    attribute :size
    attribute :free_space
    attribute :percent_free
    attribute :fault_state
    attribute :maintenance_mode
    attribute :redirected_access
  end
end
