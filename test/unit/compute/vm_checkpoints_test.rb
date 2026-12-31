# frozen_string_literal: true

require 'test_helper'

require 'fog/json'
require_relative '../../support/recording_client'

# The checkpoint pairs: one machine's checkpoints in ONE read, and one
# checkpoint's removal per mode. The direct pair answers its own shapes — a
# NOT_FOUND verdict the remover raises on (no sentinel convention exists on
# the direct surface) — and the SCVMM pair rides the module's sentinel. Both
# modes project the timestamp as an ISO string: Fog::JSON.decode does not
# parse the legacy /Date(ms)/ form, it answers the raw string.
class UnitVmCheckpointsTest < Minitest::Test
  GUID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  CP_ID = '9c1e4f2a-3b4c-4d5e-8f90-a1b2c3d4e5f6'

  def setup
    Fog.mock!
    Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')
  end

  def teardown
    Fog.unmock!
  end

  def build_client(scvmm: false)
    options = { hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
                hyperv_username: 'test', hyperv_password: 'test' }
    options[:hyperv_management_mode] = :scvmm if scvmm
    TestSupport::RecordingClient.new(**options)
  end

  def answer_with(client, body)
    client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(body, '', 0)
  end

  # -- the direct list: one shell, ISO timestamps, GUID-validated ----------------

  def test_the_direct_list_is_one_shell_with_an_iso_timestamp_projection
    client = build_client
    answer_with(client, '[]')

    client.get_vm_checkpoints(vm_id: GUID)
    _kind, script, options = client.recorded_shells.last

    assert_includes script, 'Get-VMSnapshot -VM (Get-VM', 'one machine, one shell'
    assert_includes script, "$_.CreationTime.ToString('o')",
                    'the timestamp projects as ISO — the /Date(ms)/ form decodes as a raw string'
    assert_nil options[:_target_computer]
  end

  def test_a_non_guid_machine_id_is_refused_before_the_wire
    client = build_client

    assert_raises(ArgumentError) { client.get_vm_checkpoints(vm_id: 'not-a-guid') }
    assert_empty client.recorded_shells, 'the refusal rides before any call'
  end

  def test_the_direct_list_decodes_its_rows
    client = build_client
    answer_with(client, <<~JSON)
      [{"Id": "#{CP_ID}", "Name": "cp1", "ParentSnapshotId": null, "CreationTime": "2026-12-01T08:00:00.0000000Z"}]
    JSON

    rows = client.get_vm_checkpoints(vm_id: GUID)

    assert_equal [{ id: CP_ID, name: 'cp1', parent_snapshot_id: nil,
                    creation_time: '2026-12-01T08:00:00.0000000Z' }], rows
  end

  def test_silence_and_nonsense_raise_the_service_error
    client = build_client
    answer_with(client, '')

    assert_raises(Fog::Hyperv::Errors::ServiceError) { client.get_vm_checkpoints(vm_id: GUID) }
    answer_with(client, 'not json')

    assert_raises(Fog::Hyperv::Errors::ServiceError) { client.get_vm_checkpoints(vm_id: GUID) }
  end

  # -- the direct remove: the NOT_FOUND verdict raises, the hit answers true -----

  def test_the_direct_remove_resolves_both_ids_and_rides_the_verdict
    client = build_client
    answer_with(client, '{"removed": true, "error": null}')

    assert client.remove_vm_checkpoint(vm_id: GUID, id: CP_ID)
    _kind, script, options = client.recorded_shells.last

    assert_includes script, 'Get-VM -Id', 'the machine resolves first — a miss raises the cmdlet error'
    assert_includes script, "Where-Object { [string]$_.Id -ieq '#{CP_ID}' }",
                    'the checkpoint resolves by Id, case-insensitively'
    assert_includes script, 'Remove-VMSnapshot -VMSnapshot $fogCp -Confirm:$false',
                    'the remover rides the checkpoint object'
    assert_includes script, "removed = $false; error = 'NOT_FOUND'", 'the miss answers the named verdict'
    refute options[:_retryable], 'a repeated remove of a gone checkpoint must never re-run'
  end

  def test_a_non_guid_id_is_refused_before_the_wire
    client = build_client

    assert_raises(ArgumentError) { client.remove_vm_checkpoint(vm_id: 'nope', id: CP_ID) }
    assert_raises(ArgumentError) { client.remove_vm_checkpoint(vm_id: GUID, id: 'nope') }
    assert_empty client.recorded_shells, 'the refusals ride before any call'
  end

  def test_the_not_found_verdict_raises_and_never_answers_a_bare_false
    client = build_client
    answer_with(client, '{"removed": false, "error": "NOT_FOUND"}')

    error = assert_raises(Fog::Hyperv::Errors::ServiceError) do
      client.remove_vm_checkpoint(vm_id: GUID, id: CP_ID)
    end

    assert_match(/was not found/, error.message)
  end

  def test_the_remove_silence_and_nonsense_raise_the_service_error
    client = build_client
    answer_with(client, '')

    assert_raises(Fog::Hyperv::Errors::ServiceError) { client.remove_vm_checkpoint(vm_id: GUID, id: CP_ID) }
    answer_with(client, 'not json')

    assert_raises(Fog::Hyperv::Errors::ServiceError) { client.remove_vm_checkpoint(vm_id: GUID, id: CP_ID) }
  end

  # -- the SCVMM pair: the sentinel and the measured remover shape ---------------

  def test_the_scvmm_list_reads_the_checkpoints_with_an_iso_timestamp
    client = build_client(scvmm: true)
    answer_with(client, '{"checkpoints": []}')

    client.get_scvmm_vm_checkpoints(id: GUID)
    _kind, script, options = client.recorded_shells.last

    assert_includes script, 'Get-SCVMCheckpoint -VM $fogVM -VMMServer $script:FogVmmServer',
                    'the list rides the VM parameter set with the server'
    assert_includes script, "$_.AddedTime.ToString('o')", 'the timestamp projects as ISO'
    assert options[:_retryable], 'a lost read may repeat'
  end

  def test_the_scvmm_remove_never_repeats_and_never_rems_the_server
    client = build_client(scvmm: true)
    answer_with(client, '{"removed": true}')

    assert_equal({ removed: true }, client.remove_scvmm_vm_checkpoint(id: GUID, checkpoint_id: CP_ID))
    _kind, script, options = client.recorded_shells.last

    assert_includes script, 'Remove-SCVMCheckpoint -VMCheckpoint $fogCp',
                    'the remover rides the checkpoint object'
    refute_match(/Remove-SCVMCheckpoint[^\n]*-VMMServer/, script,
                 'the measured remover shape carries NO server parameter')
    assert_includes script, "Fog-ScvmmSentinel 'FOG_SCVMM_NOT_FOUND'", 'the miss answers the named sentinel'
    refute options[:_retryable], 'a repeated remove must never re-run'
  end

  def test_the_scvmm_miss_sentinel_raises_not_found
    client = build_client(scvmm: true)
    answer_with(client, '{"fog_error": "FOG_SCVMM_NOT_FOUND", "message": "no checkpoint matches x"}')

    assert_raises(Fog::Errors::NotFound) do
      client.remove_scvmm_vm_checkpoint(id: GUID, checkpoint_id: CP_ID)
    end
  end

  # -- the mocks mirror both sides ------------------------------------------------

  def test_the_mocked_direct_list_answers_the_fixture_rows
    mock = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')

    rows = mock.get_vm_checkpoints(vm_id: GUID)

    assert_equal 2, rows.size
    assert_equal CP_ID, rows.first[:id]
    assert_equal 'cp-before-build', rows.first[:name]
    assert_nil rows.first[:parent_snapshot_id]
    assert_raises(ArgumentError) { mock.get_vm_checkpoints(name: 'vm1') }
  end

  def test_the_mocked_direct_remove_answers_the_verdict
    mock = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')

    assert mock.remove_vm_checkpoint(vm_id: GUID, id: CP_ID)
    assert_raises(ArgumentError) { mock.remove_vm_checkpoint(vm_id: GUID) }
  end

  def test_the_mocked_scvmm_pair_answers_the_fixture_shapes
    mock = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')

    rows = mock.get_scvmm_vm_checkpoints(id: GUID)

    assert_equal 2, rows.size
    assert_equal 'cp-before-build', rows.first[:name]
    assert_raises(ArgumentError) { mock.get_scvmm_vm_checkpoints(checkpoint_id: CP_ID) }
    assert_equal({ removed: true }, mock.remove_scvmm_vm_checkpoint(id: GUID, checkpoint_id: CP_ID))
    assert_equal 'pre-patch', mock.new_vm_checkpoint(vm_id: GUID, name: 'pre-patch')[:name]
    assert mock.restore_vm_checkpoint(vm_id: GUID, id: CP_ID)
    assert_equal 'pre-patch', mock.new_scvmm_vm_checkpoint(id: GUID, name: 'pre-patch')[:name]
    assert_equal({ restored: true }, mock.restore_scvmm_vm_checkpoint(id: GUID, checkpoint_id: CP_ID))
  end

  def test_the_direct_create_and_restore_compose_guarded_non_retryable_scripts
    client = build_client
    answer_with(client, %({"Id": "#{CP_ID}", "Name": "before-upgrade", "ParentSnapshotId": null, "CreationTime": "2026-12-31T00:00:00Z"}))

    row = client.new_vm_checkpoint(vm_id: GUID, name: 'before-upgrade')
    _kind, script, options = client.recorded_shells.last

    assert_equal 'before-upgrade', row[:name]
    assert_includes script, "Checkpoint-VM -VM $fogVm -SnapshotName 'before-upgrade' -Passthru"
    refute options[:_retryable]

    answer_with(client, '{"restored": true, "error": null}')

    assert client.restore_vm_checkpoint(vm_id: GUID, id: CP_ID)
    _kind, rscript, roptions = client.recorded_shells.last

    assert_includes rscript, 'Restore-VMSnapshot -VMSnapshot $fogCp -Confirm:$false'
    refute roptions[:_retryable]

    answer_with(client, '{"restored": false, "error": "NOT_FOUND"}')
    assert_raises(Fog::Hyperv::Errors::ServiceError) { client.restore_vm_checkpoint(vm_id: GUID, id: CP_ID) }
    assert_raises(ArgumentError) { client.new_vm_checkpoint(vm_id: 'bad') }
    assert_raises(ArgumentError) { client.restore_vm_checkpoint(vm_id: GUID, id: 'bad') }
  end

  def test_the_scvmm_create_and_restore_compose_guarded_non_retryable_scripts
    client = build_client(scvmm: true)
    answer_with(client, %({"ID": "#{CP_ID}", "Name": "before-upgrade", "Description": "notes", "AddedTime": "2026-12-31T00:00:00Z"}))

    row = client.new_scvmm_vm_checkpoint(id: GUID, name: 'before-upgrade', description: 'notes')
    _kind, script, options = client.recorded_shells.last

    assert_equal 'before-upgrade', row[:name]
    assert_includes script, "New-SCVMCheckpoint -VM $fogVM -VMMServer $script:FogVmmServer -Name 'before-upgrade' -Description 'notes'"
    refute options[:_retryable]

    answer_with(client, '{"restored": true}')

    assert_equal({ restored: true }, client.restore_scvmm_vm_checkpoint(id: GUID, checkpoint_id: CP_ID))
    _kind, rscript, roptions = client.recorded_shells.last

    assert_includes rscript, 'Restore-SCVMCheckpoint -VMCheckpoint $fogCp'
    refute_includes rscript, 'Restore-SCVMCheckpoint -VMCheckpoint $fogCp -VMMServer'
    refute roptions[:_retryable]
    assert_raises(ArgumentError) { client.restore_scvmm_vm_checkpoint(id: GUID, checkpoint_id: 'bad') }
  end
end
