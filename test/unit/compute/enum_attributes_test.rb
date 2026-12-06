# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/integration_service'
require 'fog/hyperv/compute/models/switch'

# The enum attribute types, through the models that carry them.
#
# The array setter rebinding _values mid-loop was the silent one: after a
# Symbol element, a following Numeric element indexed the KEY list instead of
# the values map — a mixed input stored the WRONG member without raising (the
# Hash shape is the only one the rebinding bites: an Array's "keys" are
# itself). The error messages carried a typo'd product name and an unmatched
# trailing parenthesis, and the generated values getter allocated and froze a
# fresh copy of the map on every single read.
class UnitEnumAttributesTest < Minitest::Test
  # --- enumarray: the mixed Symbol-then-Numeric leg ----------------------------

  def test_a_symbol_before_a_numeric_still_indexes_the_values_map
    service = Fog::Hyperv::Compute::IntegrationService.new(operational_status: [:Ok, 3])

    # 3 is Degraded's VALUE. The rebinding bug indexed the keys instead and
    # stored keys[3] — NonRecoverableError — without raising.
    assert_equal %i[Ok Degraded], service.operational_status
  end

  def test_the_numeric_form_answers_the_values_not_the_keys
    service = Fog::Hyperv::Compute::IntegrationService.new(operational_status: %i[Ok Degraded])

    assert_equal [2, 3], service.operational_status_num
  end

  # --- the error messages: no unmatched parenthesis ----------------------------

  def test_the_array_enum_refuses_an_unknown_member_without_a_stray_paren
    service = Fog::Hyperv::Compute::IntegrationService.new

    error = assert_raises(Fog::Hyperv::Errors::ServiceError) do
      service.operational_status = [:NotAService]
    end

    assert_includes error.message, 'is not one of'
    refute error.message.end_with?(')'), 'the unmatched trailing parenthesis is gone'
  end

  def test_the_single_enum_refuses_an_unknown_member_without_a_stray_paren
    sw = Fog::Hyperv::Compute::Switch.new

    error = assert_raises(Fog::Hyperv::Errors::ServiceError) { sw.switch_type = :Bogus }

    assert_includes error.message, 'is not one of'
    refute error.message.end_with?(')'), 'the unmatched trailing parenthesis is gone'
  end

  # --- the values getter: one frozen map, allocated once ------------------------

  def test_the_values_getter_answers_the_same_frozen_map_every_call
    sw = Fog::Hyperv::Compute::Switch.new
    # The values getter is private by design (the generated surface is); the
    # zero-allocation contract IS the private method's answer, so the reach is
    # the test — as the AST file's private-builder exception is.
    first = sw.send(:switch_type_values)

    assert_predicate first, :frozen?
    assert_same first, sw.send(:switch_type_values),
                'the getter answers the one captured map, not a fresh allocation per read'
  end
end
