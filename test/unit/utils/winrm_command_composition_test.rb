# frozen_string_literal: true

require 'test_helper'

# The composer of every WinRM command (Utils::Winrm#build_pscall) embedded
# text where the line wanted a literal: the _return_fields projection
# embedded its camelized field list as bare words (Select Name,Id), so a
# field value carrying one of the five quote characters closed its own bare
# word and one carrying a `;` composed a second statement into the pipeline.
#
# The rule the fixes share: text that rides a composed command rides as a
# single-quoted literal (PsQuote, the one owner for that escape, already
# carrying the five-quote doubling) or as a rendered integer — never as bare
# syntax. What is NOT promised: the Select line's BYTES move for every
# existing caller (Name,Id becomes 'Name','Id'), because argument-mode bare
# words already parsed as exactly those strings — the parsed arguments are
# identical, and every field-less and depth-default render is untouched. One step is
# unchanged around all of this: fields ride Fog::Hyperv.camelize first (that
# is the projection's own pre-existing step), so the expected
# bytes below carry its capitalize as well as the escape.
class UnitWinrmCommandCompositionTest < Minitest::Test
  class OfflineClient < Fog::Hyperv::Compute::Real
    def connect(_endpoint = nil)
      nil
    end
  end

  def setup
    @client = OfflineClient.new(
      hyperv_endpoint: 'http://compose.invalid:5985/wsman',
      hyperv_username: 'test',
      hyperv_password: 'test'
    )
  end

  # Keyword arguments ride through as keywords, NOT via *args: a hash
  # splatted at send() arrives as a positional argument on Ruby 3 (the real
  # run failed "wrong number of arguments (given 2, expected 1)" exactly
  # here), and build_pscall reads its meta-knobs only as keywords.
  def build(command, **options)
    @client.send(:build_pscall, command, **options).join("\n")
  end

  # --- 1. the Select list rides literals, not bare words ----------------------

  def test_the_select_list_ships_each_field_as_a_single_quoted_literal
    rendered = build('Get-VM', _return_fields: %i[name id], _ps_version: 5)

    assert_includes rendered, "Select 'Name','Id'"
  end

  def test_a_field_carrying_a_quote_closes_nothing_it_does_not_open
    # The field rides camelize first — the projection's own pre-existing step
    # (callers hand it attribute names, and capitalize is what makes an
    # attribute symbol render CamelCase). The literal's escape is what this
    # pins: the apostrophe doubled, nothing closing before it.
    rendered = build('Get-VM', _return_fields: ["o'brien"], _ps_version: 5)

    assert_includes rendered, "Select 'O''brien'"
  end

  def test_a_field_carrying_a_semicolon_stays_data
    # Hand-built expected bytes: camelize's capitalize rides the first
    # character (the rest of this lowercase field it leaves alone), the
    # typographic quote doubles, and the semicolon stays data inside the
    # literal. At base this field was worse than composition: the base log
    # shows it rendered bare as Select A’; ... — and PsQuote's own doctrine
    # is that a typographic quote opens a single-quoted literal, so base
    # shipped an opener nothing closed and the whole command arrived as an
    # unterminated-string parse error. The next test pins the quoted-free
    # field whose '; does compose a second statement.
    rendered = build('Get-VM', _return_fields: ["a\u2019; remove-item c:\\vms -recurse"], _ps_version: 5)

    assert_includes rendered, "Select 'A\u2019\u2019; remove-item c:\\vms -recurse'"
  end

  def test_a_field_carrying_a_bare_semicolon_composes_no_second_statement
    # The composition scenario with its quote characters removed: at base
    # this field rendered bare (Select Net; exit), and the ';' split the
    # pipeline — Select Net became the whole first statement and exit, then
    # ConvertTo-Json over nothing, the second. Inside the literal the ';'
    # is just data about a machine name that happens to contain one.
    rendered = build('Get-VM', _return_fields: ['net; exit'], _ps_version: 5)

    assert_includes rendered, "Select 'Net; exit'"
  end

  def test_a_call_that_names_no_fields_renders_no_select
    # The invisible-elsewhere pin: the literal only ever appears where a
    # projection was asked for.
    rendered = build('Get-VM', name: 'web1', _ps_version: 5)

    refute_includes rendered, 'Select'
  end

  # --- 2. the default depth renders byte for byte ------------------------------

  def test_the_default_depth_still_renders_byte_for_byte
    rendered = build('Get-VM', name: 'web1', _ps_version: 5)

    assert_includes rendered, 'ConvertTo-Json -Compress -Depth 1'
  end
end
