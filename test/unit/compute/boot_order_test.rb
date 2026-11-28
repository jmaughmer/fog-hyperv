# frozen_string_literal: true

require 'test_helper'

require 'fog/json'

require 'fog/hyperv/utils/boot_order'
require 'fog/hyperv/compute/requests/get_vm_boot_order'
require 'fog/hyperv/compute/requests/set_vm_boot_order'

# FOG-21 (BD-1 fog PR-1): the bootdisk seam must put HDD, DVD, NIC at the front of a
# Gen2 VM's UEFI boot order WITHOUT losing anything else that was in it. Spike 0.4
# measured why the obvious implementations fail: Set-VMFirmware -BootOrder writes the
# whole order, so a subset write silently deleted this lab VM's own hard drive from
# its boot order (the order came back N=1), and a retry that re-inserts a device
# already in the order duplicates it. The contract these tests pin:
#
#   read the current order, compute the complete expected sequence, write it in ONE
#   Set-VMFirmware, read back the full ordered identity sequence, and on any mismatch
#   restore the captured original and raise — never leave a half-reordered VM; the
#   restore and the read-back are both guarded, so a restore that itself throws, or a
#   read-back that throws after the write, still puts the VM's order back and still
#   reports both facts rather than replacing the mismatch story;
#
# classification keys on the device class rendered from the entry's Device FIRST
# ("HardDiskDrive (...)", "VMNetworkAdapter (...)", "DvdDrive (...)") and falls
# back to BootType only when that rendering is empty, because a NIC entry answers
# BootType 'Network' — BootType-first never matched a requested VMNetworkAdapter,
# double-listed the adapter, and the host refused (PR-1 lab measurement); a File
# entry has a null Device and needs the BootType fallback so it is not dropped; and
# move-if-present matches the requested device by Id against the entry's Device.Id,
# never by object reference, because a freshly fetched device object never
# reference-equals the Device inside a boot entry (that is how a retry duplicates).
class UnitBootOrderTest < Minitest::Test
  # The OfflineClient shape FOG-11 established: connect dials nothing and
  # run_cmdlist is recorded. The script's JSON answer is set per test because the
  # requests' return contract is built on it.
  class RecordingClient < Fog::Hyperv::Compute::Real
    attr_reader :list_calls
    attr_accessor :verdict

    def initialize(options)
      @list_calls = []
      @verdict = '[]'
      super
    end

    private

    def connect(_endpoint = nil)
      @connection = Struct.new(:logger).new(Struct.new(:level).new(nil))
    end

    def run_cmdlist(commands, **options)
      @list_calls << [commands, options]
      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(@verdict, '', 0)
    end
  end

  VM_ID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  DVD_ID = 'Microsoft:416E49FD-28DD-413C-9743-AA3E69E4807D\\33972D26-7EE4-49E8-8C11-C5F761133946\\0\\1\\D'

  ORDER_JSON = '[{"Position":1,"BootType":"Drive","DeviceText":"HardDiskDrive ' \
               '(Name = disk.vhdx)","DeviceId":"Microsoft:FAKE\\\\0\\\\0\\\\0","FirmwarePath":""}]'

  def setup
    @client = RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  # The whole request is one batched call: commands rendered into one script.
  def script
    commands, = @client.list_calls.first
    commands.map { |command, _args| command }.join("\n")
  end

  def call_get
    @client.get_vm_boot_order(vm_id: VM_ID, computer_name: 'HV-NODE1')
  end

  def call_set(order: ['HardDiskDrive', { 'DvdDrive' => DVD_ID }, 'VMNetworkAdapter'])
    @client.set_vm_boot_order(vm_id: VM_ID, order: order, computer_name: 'HV-NODE1')
  end

  # --- the read ---------------------------------------------------------------

  # rubocop:disable Minitest/MultipleAssertions
  def test_the_read_is_one_call_that_asks_the_firmware_and_answers_the_order
    @client.verdict = ORDER_JSON
    rows = call_get

    assert_equal 1, @client.list_calls.size
    assert_includes script, 'Get-VMFirmware'
    assert_equal 1, rows.size
    assert_equal 1, rows.first[:position]
    assert_equal 'HardDiskDrive (Name = disk.vhdx)', rows.first[:device_text],
                 'the Device rendering is the measured classification input, so the read has to carry it'
    assert_equal 'Microsoft:FAKE\\0\\0\\0', rows.first[:device_id]
  end
  # rubocop:enable Minitest/MultipleAssertions

  # --- the write: shape of the one script --------------------------------------

  def test_the_write_reads_computes_writes_and_verifies_in_one_call
    @client.verdict = ORDER_JSON
    call_set

    assert_equal 1, @client.list_calls.size,
                 'read, write and verify must share one script: separate calls leave windows ' \
                 'where another actor sees a half-reordered VM'
    assert_includes script, '-BootOrder'
    refute_includes script, '-FirstBootDevice',
                    'the measured spike says one -BootOrder write places even a freshly fetched ' \
                    'device object; -FirstBootDevice would be a second mutation of the same thing'
  end

  def test_classification_keys_on_the_device_rendering_with_boottype_only_as_fallback
    # F5 said a File entry has a null Device, so BootType must classify it — true.
    # The PR-1 lab measurement showed the other half: a NIC boot entry answers
    # BootType 'Network', and the only string carrying its class is the Device
    # rendering "VMNetworkAdapter (Name = ...)". Keying on BootType first left
    # that entry unconsumed, the fetch branch inserted the same adapter again,
    # and Set-VMFirmware refused the duplicate with WMI Element not found
    # (0x80070490) — twice on the real host, with both DVD spellings, which is
    # how it was caught. The rendering is the primary key; BootType classifies
    # only what renders empty.
    call_set

    assert_includes script, %q{$fogT = ("$($e.Device)" -split ' ')[0]},
                    'the device rendering is the primary classification key: it is the only string naming the class'
    assert_includes script, 'if ($fogT) { $fogT } else { "$($e.BootType)" }',
                    'BootType is the fallback for entries with no Device rendering (File entries), not the primary key'
  end

  def test_move_if_present_matches_the_requested_device_by_id_not_by_reference
    # F6: a device object fetched fresh never reference-equals the Device inside a
    # boot entry, so reference matching makes a retry insert a duplicate.
    call_set

    assert_includes script, '.Device.Id',
                    'presence must be decided by comparing the requested Id to each entry Device.Id'
  end

  # rubocop:disable Minitest/MultipleAssertions
  def test_the_requested_sequence_is_carried_in_the_requested_order
    call_set

    encoded = script[/ConvertFrom-Json -InputObject '([^']*)'/, 1]

    refute_nil encoded, 'the expected sequence rides into the script as JSON'

    parsed = Fog::JSON.decode(encoded.gsub("''", "'"))

    assert_equal %w[HardDiskDrive DvdDrive VMNetworkAdapter], parsed.map { |e| e['Class'] }
    assert_equal DVD_ID, parsed[1]['Id'], 'the DVD entry carries the drive Id the caller named'
    assert_nil parsed[0]['Id'], 'a class without a named Id moves the whole group'
  end
  # rubocop:enable Minitest/MultipleAssertions

  def test_unrequested_entries_keep_their_positions_after_the_requested_ones
    # The measured loss: a subset write dropped this lab VM's hard drive out of its
    # boot order entirely. The script must append every entry it did not consume.
    call_set

    assert_includes script, '$fogTaken',
                    'entries consumed by the request are tracked so every other entry survives at the tail'
    assert_includes script, 'foreach ($fogE in $fogOrig)',
                    'the tail is built by walking the captured original order, in order'
  end

  def test_a_missing_named_dvd_drive_is_refused_not_written_around
    call_set

    assert_match(/DvdDrive.*throw|throw.*DVD/m, script,
                 'a DVD Id the VM does not have must refuse the request, not write an order missing it')
  end

  # rubocop:disable Minitest/MultipleAssertions
  def test_readback_mismatch_restores_the_captured_order_then_raises
    @client.verdict = ORDER_JSON
    call_set

    restore = script[/if \(\$fogReadFail.*/m]

    refute_nil restore, 'the read-back must be compared against what was written'
    assert_includes restore, 'try { $VM | Set-VMFirmware -BootOrder $fogOrig } catch',
                    'the restore is best-effort: one that itself throws must not replace the ' \
                    'mismatch report with its own error'
    assert_includes restore, 'RESTORING THE PREVIOUS ORDER ALSO FAILED',
                    'the raise has to say whether the restore worked, including when it did not'
    assert_operator restore.index('Set-VMFirmware -BootOrder $fogOrig'), :<, restore.index('throw'),
                    'restore happens before the raise, not after'
  end
  # rubocop:enable Minitest/MultipleAssertions

  def test_a_readback_that_throws_after_the_write_still_restores_and_raises
    # Decision 3's promise is about the VM, not about the happy path: if the
    # fresh Get-VMFirmware itself throws after a successful write, the captured
    # original still has to go back and the caller still has to hear about it —
    # an ungarded read left the VM on the new order with a raw PSError instead.
    call_set

    assert_includes script, 'try { $fogBoot = @(($VM | Get-VMFirmware).BootOrder) } catch'
    assert_includes script, '$fogReadFail -or',
                    'a read-back failure flows into the same restore-then-raise path as a mismatch'
  end

  def test_the_write_answers_the_new_order_it_read_back
    @client.verdict = ORDER_JSON
    rows = call_set

    assert_equal 1, rows.size
    assert_equal 'Drive', rows.first[:boot_type]
  end

  # --- refusals that need no traffic -------------------------------------------

  def test_unknown_classes_are_refused_before_any_call
    err = assert_raises(ArgumentError) { call_set(order: ['FloppyDrive']) }
    assert_match(/FloppyDrive/, err.message)
    assert_empty @client.list_calls, 'a refused request must not have reached the host'
  end

  def test_a_repeated_class_is_refused
    assert_raises(ArgumentError) { call_set(order: %w[HardDiskDrive HardDiskDrive]) }
    assert_empty @client.list_calls
  end

  def test_an_empty_order_is_refused
    assert_raises(ArgumentError) { call_set(order: []) }
    assert_empty @client.list_calls
  end

  def test_only_a_dvd_drive_may_be_named_by_id
    # HardDiskDrive/VMNetworkAdapter move as groups; naming one of them by Id asks
    # the request to drop the others of its class silently, which the group rule
    # forbids. DVD is the one class the seam drives through a specific drive Id.
    assert_raises(ArgumentError) { call_set(order: [{ 'HardDiskDrive' => 'some-id' }]) }
    assert_empty @client.list_calls
  end

  # rubocop:disable Minitest/MultipleAssertions
  def test_a_named_entry_with_a_blank_id_is_refused
    # The script reads an empty Id as "the whole class", so { 'DvdDrive' => nil }
    # or => '' is not naming one drive — it silently moves every DVD drive while
    # looking like a specific one. The bare class name is how a caller says that.
    assert_raises(ArgumentError) { call_set(order: [{ 'DvdDrive' => nil }]) }
    assert_raises(ArgumentError) { call_set(order: [{ 'DvdDrive' => '' }]) }
    assert_raises(ArgumentError) { call_set(order: [{ 'DvdDrive' => '   ' }]) }
    assert_empty @client.list_calls, 'refused at normalization, no traffic'
  end
  # rubocop:enable Minitest/MultipleAssertions

  def test_order_entries_must_be_names_or_one_pair_hashes
    assert_raises(ArgumentError) { call_set(order: [%w[HardDiskDrive DvdDrive]]) }
    assert_raises(ArgumentError) { call_set(order: [{ 'DvdDrive' => DVD_ID, 'extra' => 1 }]) }
    assert_empty @client.list_calls
  end
  # --- Gen 1: the BIOS boot order rides the same two requests --------------------

  # The generation branch lives inside the script: a Gen1 VM answers with its
  # BIOS class tokens, a Gen2 VM with its UEFI entries, both in one row shape —
  # the caller's vocabulary is fog classes either side, and the caller never
  # has to know which firmware it is talking to to READ the order.
  # rubocop:disable-next Minitest/MultipleAssertions
  def test_the_read_branches_on_generation_inside_one_script
    call_get

    assert_includes script, 'if ($VM.Generation -eq 1)'
    assert_includes script, '$fogBios = @((Get-VMBios -VM $VM).BootOrder)'
    assert_includes script, '$fogBoot = @(($VM | Get-VMFirmware).BootOrder)'
    assert_includes script, "BootType     = 'BiosDevice'"
  end

  # A decoded BIOS row keeps the UEFI row's shape: the token is the id,
  # firmware_path stays empty — a BIOS entry addresses a class, not a device.
  def test_a_bios_row_decodes_in_the_uefi_shape
    @client.verdict = '[{"Position":1,"BootType":"BiosDevice","DeviceText":"CD",' \
                      '"DeviceId":"CD","FirmwarePath":""}]'

    row = call_get.first

    assert_equal 'BiosDevice', row[:boot_type]
    assert_equal 'CD', row[:device_id]
    assert_equal '', row[:firmware_path]
  end

  # The Gen1 write is the same contract in BIOS vocabulary: classes mapped to
  # tokens, the requested front over the rest of the captured order, ONE
  # Set-VMBios for the complete list, and a read-back that restores the
  # captured order on any disagreement — a BIOS write replaces the whole order
  # too, so the whole-order trap is the same trap and the restore promise is
  # the same promise.
  # rubocop:disable-next Minitest/MultipleAssertions
  def test_the_gen1_write_maps_classes_writes_once_and_restores_on_mismatch
    call_set(order: %w[DvdDrive HardDiskDrive])

    assert_includes script, "HardDiskDrive = 'IDE'"
    assert_includes script, "DvdDrive = 'CD'"
    assert_includes script, "VMNetworkAdapter = 'LegacyNetworkAdapter'"
    assert_includes script, 'Set-VMBios -VM $VM -BootOrder $fogNew'
    assert_includes script, 'Set-VMBios -VM $VM -BootOrder $fogOrig',
                    'the mismatch path puts the captured order back before it raises'
    assert_includes script, '-not $fogFront.Contains($_)',
                    'entries the request did not name keep their place behind the front'
  end

  # A BIOS order addresses classes, never one drive: a DvdDrive Id pair is
  # refused by the Gen1 branch rather than silently widened to the whole CD
  # class, because which drive the caller meant is a fact the Gen1 firmware
  # cannot hold.
  def test_the_gen1_branch_refuses_a_dvd_drive_id_pair
    call_set(order: [{ 'DvdDrive' => DVD_ID }])

    assert_includes script, 'Id pair has no BIOS meaning'
  end

  # A requested class the BIOS order does not carry cannot be moved, and
  # inventing an entry would be a firmware write nobody verified against.
  def test_the_gen1_branch_refuses_a_class_the_bios_order_does_not_carry
    call_set(order: ['VMNetworkAdapter'])

    assert_includes script, 'carries no entry for'
  end
end
