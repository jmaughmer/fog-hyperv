# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/network_adapter_vlan'

class UnitVLANTest < Minitest::Test
  # The parent surface update reads to address the write.
  class StubParent
    def computer_name
      'NODE1'
    end

    def vm_id
      '416e49fd-28dd-413c-9743-aa9e69e4807d'
    end

    # rubocop:disable-next Naming/PredicatePrefix -- mirrors fog's is_management_os attribute reader
    def is_management_os
      false
    end

    def id
      'nic-id'
    end
  end

  # An unmodified object answers nothing — the write returns nil.
  class NilAnswerService
    attr_reader :calls

    def initialize
      @calls = []
    end

    def set_vm_network_adapter_vlan(**args)
      @calls << args
      nil
    end
  end

  def test_vlanlist_render
    assert_equal '1,10,20,40', Fog::Hyperv::Compute::NetworkAdapterVlan.render_vlan_list([1, 10, 20, 40].shuffle)
    assert_equal '1-4', Fog::Hyperv::Compute::NetworkAdapterVlan.render_vlan_list([1, 2, 3, 4].shuffle)
    assert_equal '1,3-8,10', Fog::Hyperv::Compute::NetworkAdapterVlan.render_vlan_list([1, *(3..8), 10].shuffle)
    assert_equal '1,10-20,22-30', Fog::Hyperv::Compute::NetworkAdapterVlan.render_vlan_list([1, *(10..20), *(22..30)].shuffle)
    assert_equal '1,10-30', Fog::Hyperv::Compute::NetworkAdapterVlan.render_vlan_list([1, *(10..20), *(21..30)].shuffle)
    assert_equal '1-4096', Fog::Hyperv::Compute::NetworkAdapterVlan.render_vlan_list((1..4096).to_a.shuffle)
  end

  def test_update
    vlan_setting = Fog::Hyperv::Compute::NetworkAdapterVlan.new(
      parent_adapter: Object.new,
      service: Object.new,

      operation_mode: :Untagged,
      private_vlan_mode: :Isolated,

      access_vlan_id: 1,
      native_vlan_id: 2,
      primary_vlan_id: 3,
      secondary_vlan_id: 4,

      allowed_vlan_id_list: [1, 2, 3],
      secondary_vlan_id_list: [1, 2, 3]
    )

    assert vlan_setting.instance_variable_get :@old

    refute_predicate vlan_setting, :dirty?
    assert_equal({}, vlan_setting.send(:build_changelist))

    vlan_setting.operation_mode = :Access

    assert_equal({ access: true, vlan_id: 1 }, vlan_setting.send(:build_changelist))
    vlan_setting.instance_variable_set :@old, vlan_setting.dup

    vlan_setting.access_vlan_id = 2

    assert_equal({ access: true, vlan_id: 2 }, vlan_setting.send(:build_changelist))
    vlan_setting.instance_variable_set :@old, vlan_setting.dup

    vlan_setting.operation_mode = :Trunk

    assert_equal({ trunk: true, native_vlan_id: 2, allowed_vlan_id_list: '1-3' }, vlan_setting.send(:build_changelist))
    vlan_setting.instance_variable_set :@old, vlan_setting.dup

    vlan_setting.native_vlan_id = 3

    assert_equal({ trunk: true, native_vlan_id: 3, allowed_vlan_id_list: '1-3' }, vlan_setting.send(:build_changelist))
    vlan_setting.instance_variable_set :@old, vlan_setting.dup

    vlan_setting.operation_mode = :Private

    assert_equal({ isolated: true, primary_vlan_id: 3, secondary_vlan_id: 4 }, vlan_setting.send(:build_changelist))
    vlan_setting.instance_variable_set :@old, vlan_setting.dup

    vlan_setting.private_vlan_mode = :Community

    assert_equal({ community: true, primary_vlan_id: 3, secondary_vlan_id: 4 }, vlan_setting.send(:build_changelist))
    vlan_setting.instance_variable_set :@old, vlan_setting.dup

    vlan_setting.private_vlan_mode = :Promiscuous

    assert_equal({ promiscuous: true, primary_vlan_id: 3, secondary_vlan_id_list: '1-3' }, vlan_setting.send(:build_changelist))
    vlan_setting.instance_variable_set :@old, vlan_setting.dup

    vlan_setting.primary_vlan_id = 4

    assert_equal({ promiscuous: true, primary_vlan_id: 4, secondary_vlan_id_list: '1-3' }, vlan_setting.send(:build_changelist))
    vlan_setting.instance_variable_set :@old, vlan_setting.dup
  end

  # An unmodified object answers nothing: the caller hands that {} to
  # merge_attributes. Keys the answer did not carry are not empty answers —
  # the old normalization clobbered on absence and wiped both VLAN lists
  # through every unmodified update.
  def test_an_unmodified_answer_preserves_the_vlan_lists
    service = NilAnswerService.new
    vlan_setting = Fog::Hyperv::Compute::NetworkAdapterVlan.new(
      parent_adapter: StubParent.new,
      service: service,
      operation_mode: :Trunk,
      allowed_vlan_id_list: [1, 2, 3],
      native_vlan_id: 2,
      secondary_vlan_id_list: [4]
    )

    vlan_setting.native_vlan_id = 5
    vlan_setting.update

    assert_equal 1, service.calls.size, 'the change still fires the write'
    assert_equal [1, 2, 3], vlan_setting.allowed_vlan_id_list,
                 'an empty answer is not an empty list'
    assert_equal [4], vlan_setting.secondary_vlan_id_list
  end
end
