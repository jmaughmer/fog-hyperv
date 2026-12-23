# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/utils/boot_order'
require 'fog/hyperv/compute/requests/attach_vm_boot_dvd'

# The bootdisk attach compound: mount the media and move the DVD first in the
# boot order in ONE shell. The split this replaces — five requests over two
# shells' worth of round trips — left windows where a dropped connection left
# a mounted ISO whose order never moved, or an order pointing at media that
# never landed. These tests pin the compound's promises:
#
#   one batched call carrying drive find/add, media set, optional Secure Boot
#   template (guard first: a refused attach has changed nothing), and the
#   reorder with set_vm_boot_order's read-back/restore contract;
#
#   promotion by device Id on the UEFI side (entry moved when present, fresh
#   device placed when the order lacks it) and CD-token promotion on the
#   BIOS side — the caller needs no firmware read to attach;
#
#   the answer is the new order in get_vm_boot_order's row shape.
class UnitAttachVmBootDvdTest < Minitest::Test
  # The OfflineClient shape: connect dials nothing and run_cmdlist is recorded.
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
  PATH = 'C:\\ClusterStorage\\Volume1\\boot-disks\\host.example.com.iso'
  TEMPLATE = 'MicrosoftUEFICertificateAuthority'

  ORDER_JSON = '[{"Position":1,"BootType":"Drive","DeviceText":"DvdDrive ' \
               '(Name = dvd)","DeviceId":"Microsoft:FAKE\\\\0\\\\0\\\\1","FirmwarePath":""}]'

  def setup
    @client = RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  def call(path: PATH, template: nil)
    @client.attach_vm_boot_dvd(vm_id: VM_ID, path: path, secure_boot_template: template,
                               computer_name: 'NODE1')
  end

  def script
    commands, = @client.list_calls.first
    commands.map { |command, _args| command }.join("\n")
  end

  def test_the_whole_attach_rides_one_call_and_one_target
    @client.verdict = ORDER_JSON
    call

    assert_equal 1, @client.list_calls.size,
                 'media write and reorder share one script: split calls leave windows ' \
                 'for a half-attached VM between them'
    _commands, options = @client.list_calls.first

    assert_equal 'NODE1', options[:target_computer],
                 'a clustered machine is attached THROUGH its holding node'
    assert_includes script, 'Get-VMDvdDrive'
    assert_includes script, 'Add-VMDvdDrive -PassThru'
    assert_includes script, 'Set-VMDvdDrive'
    assert_includes script, '-BootOrder'
    refute_includes script, '-FirstBootDevice'
  end

  def test_the_media_path_rides_quote_escaped
    call(path: "C:\\sneaky\\it's.iso")

    assert_includes script, "'C:\\sneaky\\it''s.iso'",
                    'the single quote doubles inside the PS single-quoted string'
  end

  def test_the_media_write_rides_the_cluster_dance_behind_a_read_back_proof
    # A clustered machine applies the media while
    # the cmdlet's automatic sync throws, so attach swallows only that message,
    # proves the drive read back the media it was given, and only then runs the
    # documented VMId sync.
    call

    assert_includes script, "$fogClustered = (& { $WarningPreference = 'SilentlyContinue'",
                    'the cluster guard rides the scoped warning suppression the cluster reads use'
    assert_includes script,
                    'catch { if (-not $fogClustered) { throw }; ' \
                    "if ($_.Exception.Message -notlike '*Update-ClusterVirtualMachineConfiguration*') { throw }; $true }"
    assert_includes script, "$fogSwallowed = & { $WarningPreference = 'SilentlyContinue'; try { $DVD | Set-VMDvdDrive -Path '",
                    'the write rides the scope the nested cluster sync renders through: a ' \
                    '-WarningAction on the cmdlet does not reach that warning'
    refute_includes script, 'if ($fogSwallowed) {',
                    'attach proves the drive unconditionally: its own read-back follows the write'
    assert_includes script, '$fogDriveBack = @($VM | Get-VMDvdDrive) | Where-Object { $_.Id -eq $DVD.Id }'
    assert_includes script, 'Update-ClusterVirtualMachineConfiguration -VMId ([guid]$VM.Id) -WarningAction SilentlyContinue',
                    'the sync call is warning-suppressed at the cmdlet and stream, clustered-only'
    assert_operator script.index('Set-VMDvdDrive'), :<, script.index('$fogDriveBack'),
                    'the proof reads the drive after the write'
    assert_operator script.index('$fogDriveBack'), :<, script.index('Update-ClusterVirtualMachineConfiguration -VMId'),
                    'the cluster is synced only onto media the proof accepted'
  end

  def test_the_added_drive_assignment_rides_the_outer_scope
    # An assignment inside an & { } scriptblock stays local to it: the add
    # would answer a drive the caller never sees, and the attach would refuse
    # with "no DVD drive, existing or added" on every VM with no drive yet.
    call

    assert_includes script, '$DVD = $VM | Add-VMDvdDrive -PassThru -ErrorAction Stop',
                    'the add assigns the held drive in the scope the guard reads'
    refute_match(/& \{[^}]*\$DVD = \$VM \| Add-VMDvdDrive/, script,
                 'the assignment must not be trapped inside a nested scriptblock')
  end

  def test_the_added_drive_takes_the_default_controller_slot
    # Add-VMDvdDrive names no controller, so the drive lands on SCSI bus 0,
    # location 1 — the slot the disk numbering skips. Naming one here would
    # move the reservation under the disks.
    call

    assert_includes script, '$DVD = $VM | Add-VMDvdDrive -PassThru -ErrorAction Stop'
    refute_match(/Add-VMDvdDrive.*-Controller(Number|Location|Type)/, script,
                 'the add names no controller: the default bus 0, location 1 is the reservation')
  end

  def test_no_template_means_no_firmware_write_at_all
    call

    refute_includes script, 'SecureBootTemplate'
  end

  def test_a_template_is_guarded_to_generation_2_and_written_before_the_media
    call(template: TEMPLATE)

    assert_includes script, "Set-VMFirmware -SecureBootTemplate '#{TEMPLATE}'"
    assert_includes script, '$VM.Generation -ne 2'
    assert_operator script.index('SecureBootTemplate'), :<, script.index('Set-VMDvdDrive'),
                    'the template is the host-dependent write, so it runs first and a ' \
                    'refused attach has changed nothing'
  end

  def test_the_uefi_half_promotes_the_drive_by_device_id
    call

    assert_includes script, %q{((fog-class $_) -eq 'DvdDrive') -and ((fog-id $_) -eq "$($DVD.Id)")},
                    'presence is decided by comparing the held drive Id to each entry Device.Id'
    assert_includes script, '$fogExp.Add($DVD)',
                    'a drive the order does not carry yet is placed, not refused'
    assert_includes script, 'foreach ($fogE in $fogOrig)',
                    'every entry the promotion did not consume rides the tail, in order'
  end

  def test_the_uefi_half_keeps_the_read_back_restore_contract
    call

    assert_includes script, 'try { $fogBoot = @(($VM | Get-VMFirmware).BootOrder) } catch'
    assert_includes script, 'try { $VM | Set-VMFirmware -BootOrder $fogOrig } catch',
                    'a mismatched read-back restores the captured order before it raises'
    assert_includes script, 'throw ("attach_vm_boot_dvd: $fogWhy; $fogBack")',
                    'the raise names the compound that failed, not its sibling request'
  end

  def test_the_bios_half_promotes_the_cd_token_and_restores_on_mismatch
    call

    assert_includes script, '$fogOrig -notcontains \'CD\''
    assert_includes script, "$fogNew = @('CD') + @($fogOrig | Where-Object { $_ -ne 'CD' })"
    assert_includes script, 'Set-VMBios -VM $VM -StartupOrder $fogNew'
    assert_includes script, 'Set-VMBios -VM $VM -StartupOrder $fogOrig',
                    'the BIOS write replaces the whole order too, so the restore promise is the same promise'
  end

  # The BIOS cmdlet answers -StartupOrder/.StartupOrder
  # and has no BootOrder at all (reading that phantom property answers empty,
  # which made every attach refuse), and a partial write is rejected — so an
  # empty read must materialize the complete default set, never write back bare.
  def test_the_bios_half_materializes_the_host_default_for_an_empty_order
    call

    assert_includes script, '$fogReported = @((Get-VMBios -VM $VM).StartupOrder)'
    assert_includes script, "$fogDefault = @('CD','IDE','LegacyNetworkAdapter','Floppy')"
    assert_includes script, '$fogOrig = if ($fogReported.Count -eq 0) { $fogDefault } else { $fogReported }'
    refute_includes script, 'Set-VMBios -VM $VM -BootOrder', 'the BIOS cmdlet has no -BootOrder parameter'
    refute_includes script, '(Get-VMBios -VM $VM).BootOrder', 'the BIOS object has no .BootOrder property'
  end

  def test_the_attach_answers_the_new_order_it_read_back
    @client.verdict = ORDER_JSON
    rows = call

    assert_equal 1, rows.size
    assert_equal 'DvdDrive (Name = dvd)', rows.first[:device_text]
  end

  def test_a_blank_path_is_refused_before_any_traffic
    assert_raises(ArgumentError) { call(path: '   ') }
    assert_empty @client.list_calls
  end
end
