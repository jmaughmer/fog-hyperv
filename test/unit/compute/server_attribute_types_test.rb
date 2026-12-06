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
# hypervdatetime: the wire formats a host actually answers, dispatched by
# explicit type and shape. The old setter discriminated on
# respond_to?(:to_i) — which Ruby 3.4+ answers true for EVERY String
# (String#to_i is core there) — so the PS 7 long form was swallowed into the
# epoch branch (2026 -> 1970-01-01), and a PS 5.1 nested-object Hash raised.
# The dispatch now covers the epoch form (signed), the long form, the
# uncamelized Hash, Numeric, and nil.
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

  def test_a_negative_epoch_rides_its_sign
    created = created_with('/Date(-86400000)/')

    assert_equal [1969, 12, 31], [created.year, created.month, created.day],
                 'the unsigned regex read a negative epoch as garbage or dropped the sign'
  end

  def test_the_ps7_long_form_parses_as_a_time_not_an_epoch
    created = created_with('2026-01-02T10:11:12Z')

    assert_equal [2026, 1, 2, 10, 11, 12], [created.year, created.month, created.day, created.hour, created.min, created.sec],
                 'String#to_i is core on Ruby 3.4+: the old discriminator answered 2026 and landed in 1970'
  end

  def test_an_uncamelized_ps_datetime_hash_rides_its_payload
    assert_equal 2026, created_with(date_time: '2026-01-02T10:11:12Z').year
    assert_equal 2026, created_with(value: '2026-01-02T10:11:12Z').year
    assert_nil created_with(other: 1), 'a Hash carrying neither payload answers nil, not a crash'
  end

  def test_a_numeric_answers_the_epoch_millisecond_form
    assert_equal Fog::Time.at(123_456.789), created_with(123_456_789)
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
