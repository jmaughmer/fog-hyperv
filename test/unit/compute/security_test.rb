# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/server'
require 'fog/hyperv/compute/models/security'
require 'fog/hyperv/compute/requests/get_vm_security'
require 'fog/hyperv/compute/requests/enable_vm_tpm'
require 'fog/hyperv/compute/requests/disable_vm_tpm'
require 'fog/hyperv/compute/requests/set_vm_key_protector'
require_relative '../../support/recording_client'

# The Security model's identity, snapshot and wire targeting.
#
# The identity used to be Object#hash aliased: never nil, so persisted? was
# unconditionally true for every instance — a lie the @old snapshot in
# Model#initialize quietly rode on (the snapshot is the only reason update's
# old.tpm_enabled diff works at all). Identity is now the attached VM's id:
# persisted? answers the truth, and the birth anchor still exists for every
# persisted Security, so update's diff rides it without a re-read.
#
# The TPM write names the node the way set_vm_security does — Enable/Disable-
# VMTPM run where the VM lives, not wherever this client happens to point —
# and re-anchors old.tpm_enabled, so a TPM-only save leaves dirty? false and
# a second save issues no wire call.
class UnitSecurityTest < Minitest::Test
  VM_ID = '6cc7ff7b-2d34-4b52-8f97-5f0fef77e04e'
  NODE = 'NODE1'

  def setup
    @client = TestSupport::RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  def build_server(tpm: false)
    @client.answer = security_answer(tpm_enabled: tpm)
    Fog::Hyperv::Compute::Server.new(
      service: @client, id: VM_ID, name: 'web1', computer_name: NODE, generation: :UEFI
    )
  end

  def security_answer(tpm_enabled:)
    {
      tpm_enabled: tpm_enabled,
      ksd_enabled: true,
      shielded: false,
      encrypt_state_and_vm_migration_traffic: false,
      virtualization_based_security_opt_out: false,
      bind_to_host_tpm: false
    }
  end

  def shells_carrying(cmdlet)
    @client.recorded_shells.select do |_kind, commands, _options|
      commands.any? { |cmd, _opts| cmd.to_s.include?(cmdlet) }
    end
  end

  # A persisted Security IS its VM's id — not the object's hash — and a
  # vm-less one answers nil, which is what makes persisted? truthful.
  def test_persisted_answers_the_vm_not_the_object
    orphan = Fog::Hyperv::Compute::Security.new(tpm_enabled: true)

    refute_predicate orphan, :persisted?
    assert_nil orphan.identity

    server = build_server
    attached = Fog::Hyperv::Compute::Security.new(service: @client, vm: server, tpm_enabled: true)

    assert_predicate attached, :persisted?
    assert_equal VM_ID, attached.identity
    assert_empty @client.recorded_shells, 'identity must not dial'
  end

  # The read costs exactly ONE Get-VMSecurity shell per Server — memoised on
  # the association — and the second direction: the anchor update diffs
  # against is the birth snapshot, never a dup.reload on first touch.
  def test_the_security_read_happens_once_and_the_anchor_never_reloads
    server = build_server
    security = server.security
    again = server.security

    assert_same security, again, 'the association memoises the read'
    assert_equal 1, shells_carrying('Get-VMSecurity').size

    security.tpm_enabled = true
    security.save

    assert_equal 1, shells_carrying('Get-VMSecurity').size,
                 'the anchor update diffs against is the birth snapshot, never a re-read'
  end

  # true -> false rides Disable-VMTPM, and the cmdlet is told WHICH node to
  # run on: a client that is not the VM's own endpoint used to run it at home.
  def test_a_tpm_write_names_the_node_it_runs_on
    security = build_server(tpm: true).security

    security.tpm_enabled = false
    security.save

    disables = shells_carrying('Disable-VMTPM')

    assert_equal 1, disables.size
    assert_equal NODE, disables.first.last[:target_computer],
                 'the TPM write must name the node the VM lives on'
  end

  # A TPM-only save re-anchors the snapshot: dirty? answers false afterwards,
  # and a second save issues zero wire calls — every save re-issuing the
  # cmdlet was the stale-anchor bug.
  def test_a_tpm_only_save_leaves_no_dirty_and_no_second_wire_call
    security = build_server.security

    security.tpm_enabled = true
    security.save

    enables = shells_carrying('Enable-VMTPM')

    assert_equal 1, enables.size
    assert_equal NODE, enables.first.last[:target_computer]
    refute_predicate security, :dirty?, 'a saved TPM flip must leave nothing dirty'

    security.save

    assert_equal 1, shells_carrying('Enable-VMTPM').size,
                 'a second save must not re-issue the TPM cmdlet'
    assert_equal 1, shells_carrying('Get-VMSecurity').size,
                 'the save must not re-read the security it just wrote'
  end

  # Set-VMKeyProtector's parameter is <Byte[]>: the protector form that binds
  # cleanly is the byte array key_protector answers — a binary String dies at
  # Fog::JSON.encode before any host sees it. The String form is refused with
  # a clear ArgumentError naming the byte array, before any wire.
  def test_a_string_protector_is_refused_before_the_wire
    server = build_server
    security = server.security
    before = @client.recorded_shells.size

    error = assert_raises(ArgumentError) { security.change_key_protector("\x00\x01binary") }

    assert_includes error.message, 'byte array'
    assert_equal before, @client.recorded_shells.size, 'the refusal precedes the wire'
  end

  # The symbol forms ride — and the write declares itself raw output: the
  # cmdlet is void without -Passthru, so no JSON tail is composed for it.
  def test_the_symbol_forms_ride_the_void_write
    server = build_server
    security = server.security

    assert security.change_key_protector(:new)
    assert security.change_key_protector(:last)

    new_shell, last_shell = @client.recorded_shells.last(2)
    new_commands, new_options = new_shell[1..]
    last_commands, last_options = last_shell[1..]

    assert new_options[:skip_json], 'the void write composes no JSON tail'
    assert last_options[:skip_json]
    assert new_commands.any? { |cmd, opts| cmd.to_s.include?('Set-VMKeyProtector') && opts[:new_local_key_protector] }
    assert last_commands.any? { |cmd, opts| cmd.to_s.include?('Set-VMKeyProtector') && opts[:restore_last_known_good_key_protector] }
  end
end
