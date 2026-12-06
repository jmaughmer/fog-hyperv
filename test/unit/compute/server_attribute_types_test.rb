# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/server'

# The two wire-shaped attribute types, through the model that carries them.
#
# hypervtimespan: PowerShell serialises a TimeSpan over a day as d.hh:mm:ss,
# and the old split(':').map(&:to_f) read "1.02:03:04" as DECIMAL hours —
# ~3,856 s for a machine actually up 93,784 s. The setter now matches the
# explicit shape (an optional day group, fractional seconds, an optional
# leading sign), and nil answers nil instead of raising NoMethodError.
#
# hypervdatetime: the same nil exposure (.include? on nil); nil now answers
# nil instead of raising. (The long-form shape carries a pre-existing
# misdiscrimination on Ruby 3.4+, where String#to_i is core and the
# respond_to?(:to_i) branch swallows it; the epoch-millisecond form — the
# one the wire actually sends — is unaffected.)
class UnitServerAttributeTypesTest < Minitest::Test
  # ---- hypervtimespan (Server#uptime) ----

  def test_a_day_plus_hours_is_seconds_not_decimal_hours
    assert_in_delta 93_784.0, up('1.02:03:04'), 0.0001
  end

  def test_plain_forms_and_fractional_seconds
    assert_in_delta 7_384.0, up('02:03:04'), 0.0001
    assert_in_delta 7_384.5, up('02:03:04.5000000'), 0.0001
    assert_in_delta 30.0, up('00:00:30'), 0.0001
  end

  def test_a_leading_sign_rides_the_total
    assert_in_delta(-7_384.0, up('-02:03:04'), 0.0001)
  end

  def test_numeric_and_hash_forms
    assert_in_delta 3_661.5, up(3_661.5), 0.0001
    assert_in_delta 30.0, up(30), 0.0001
    assert_equal 100, up({ total_seconds: 100 })
  end

  def test_nil_answers_nil
    assert_nil up(nil)
  end

  # ---- hypervdatetime (Server#creation_time) ----

  def test_the_epoch_millisecond_form_still_parses
    assert_equal Fog::Time.at(123_456.789), created_with('/Date(123456789)/')
  end

  def test_nil_creation_time_answers_nil
    assert_nil created_with(nil)
  end

  def up(value)
    Fog::Hyperv::Compute::Server.new(uptime: value).uptime
  end

  def created_with(value)
    Fog::Hyperv::Compute::Server.new(creation_time: value).creation_time
  end
end
