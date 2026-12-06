# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/cluster_virtual_machine_role'
require 'fog/hyperv/compute/models/cluster_virtual_machine_roles'
require 'fog/hyperv/compute/models/cluster_node'
require 'fog/hyperv/compute/models/cluster_nodes'
require 'fog/hyperv/compute/models/cluster_shared_volume'
require 'fog/hyperv/compute/models/cluster_shared_volumes'

# A nil or blank filter is not a filter — it unfilters the query. The role
# collection's own comment forbids the outcome (an unfiltered cluster read
# answers somebody else's role via .first), but the guard only checked
# filters.empty?, and get(vm_id: nil) sails through with a {vm_id: nil}
# hash. The node and shared-volume collections had no guard at all.
class UnitClusterCollectionGuardsTest < Minitest::Test
  ROLE_VM_ID = '416e49fd-28dd-413c-9743-aa9e69e4807d'

  class FakeClusterService
    attr_reader :calls

    def initialize
      @calls = []
    end

    def get_cluster_virtual_machine_role(**args)
      @calls << [:role, args]
      {}
    end

    def get_cluster_node(**args)
      @calls << [:node, args]
      {}
    end

    def get_cluster_shared_volume(**args)
      @calls << [:shared_volume, args]
      {}
    end
  end

  def setup
    @service = FakeClusterService.new
  end

  def test_the_role_get_refuses_nil_and_blank_filters
    collection = Fog::Hyperv::Compute::ClusterVirtualMachineRoles.new(service: @service)

    [
      -> { collection.get },
      -> { collection.get('') },
      -> { collection.get(vm_id: nil) },
      -> { collection.get(vm_id: '') },
      -> { collection.get(vm_id: '   ') }
    ].each_with_index do |leg, i|
      assert_raises(ArgumentError, "leg #{i} must raise") { leg.call }
    end
    assert_empty @service.calls, 'a refused lookup never reaches the wire'
  end

  # The widening stops at the blank: a real filter still rides, and a blank
  # sibling is dropped rather than unfiltering the query.
  def test_the_role_get_passes_only_non_blank_filters
    collection = Fog::Hyperv::Compute::ClusterVirtualMachineRoles.new(service: @service)

    collection.get(vm_id: ROLE_VM_ID, name: '')

    _kind, args = @service.calls.first

    assert_equal ROLE_VM_ID, args[:vm_id]
    refute args.key?(:name), 'the blank name was dropped, not sent as a filter'
  end

  def test_the_node_and_shared_volume_gets_refuse_blank_names
    nodes = Fog::Hyperv::Compute::ClusterNodes.new(service: @service)
    volumes = Fog::Hyperv::Compute::ClusterSharedVolumes.new(service: @service)

    [nil, '', '  '].each do |name|
      assert_raises(ArgumentError) { nodes.get(name) }
      assert_raises(ArgumentError) { volumes.get(name) }
    end
    assert_empty @service.calls

    nodes.get('NODE1')
    volumes.get('CSV1')

    assert_equal %i[node shared_volume], @service.calls.map(&:first)
  end
end
