# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/bios'

# The @old snapshot shared mutable attribute VALUES with the live model (the
# dup shallow-copied @attributes), so the documented in-place edit pattern —
# bios.startup_order.delete :CD; bios.save — rewrote the snapshot too:
# dirty? answered false and save silently did nothing. The snapshot's Hash,
# Array, and String values are now the snapshot's own.
class UnitModelSnapshotTest < Minitest::Test
  VM_ID = '1c51c4ee-df90-4cee-a9f7-218888711248'

  def loaded_bios
    # identity :vm_id — a loaded BIOS is persisted, so initialize anchors @old.
    Fog::Hyperv::Compute::Bios.new(service: nil, vm_id: VM_ID, computer_name: 'HOST01.example.com',
                                   startup_order: %i[Floppy CD IDE LegacyNetworkAdapter NetworkAdapter VHD])
  end

  def test_an_in_place_array_edit_is_a_change_against_the_snapshot
    bios = loaded_bios

    refute_predicate bios, :dirty?
    bios.startup_order.delete(:CD)

    assert_predicate bios, :dirty?,
                     'the documented delete-and-save pattern must read as a change; the shallow @old ' \
                     'saw its own edit and answered clean'
    assert_equal [:startup_order], bios.dirty, 'and the change is exactly the edited attribute'
  end

  # A dup starts WITHOUT a snapshot — every dup would otherwise carry
  # the snapshot it was duped from, a linked list that grows with each dup —
  # and the anchor rides the merge alone (initialize's second anchor chained
  # the very snapshot merge_attributes had just set).
  def test_a_dup_starts_clean_without_a_snapshot_chain
    bios = loaded_bios

    assert bios.instance_variable_defined?(:@old), 'the persisted model anchors from birth'

    copy = bios.dup

    refute copy.instance_variable_defined?(:@old), 'the dup carries no snapshot to chain'
    refute_same bios.attributes[:startup_order], copy.attributes[:startup_order],
                'and the copy never shares the original mutable values'
  end

  def test_a_merge_replaces_the_snapshot_instead_of_chaining_it
    bios = loaded_bios
    first = bios.instance_variable_get(:@old)

    bios.merge_attributes(name: 'renamed')
    second = bios.instance_variable_get(:@old)

    refute_same first, second, 'the merge anchors a fresh snapshot'
    refute second.instance_variable_defined?(:@old), 'and the fresh snapshot chains nothing'
  end
end
