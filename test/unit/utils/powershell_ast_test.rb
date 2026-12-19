# frozen_string_literal: true

require 'English'
require 'test_helper'

# Real PowerShell AST validation for every script fog renders. This file is
# the one place tests may reach private script builders through send — the
# private builders' output IS the contract here.
# Runs ALONGSIDE powershell_if_condition_test.rb (the source scan stays: it
# covers every script under lib/ and runs where pwsh is absent). Here scripts
# are BUILT through the same generators that ship them down the wire, then
# parsed with System.Management.Automation.Language.Parser — the parser
# PowerShell itself uses — via pwsh, which catches what a source scan cannot
# (stray quotes, unterminated strings, the missing-paren class).
class UnitPowershellAstTest < Minitest::Test
  PWSH = %w[pwsh pwsh-preview].find { |c| system("which #{c} >/dev/null 2>&1") }

  def setup
    skip 'pwsh not installed — PowerShell AST gate skipped' unless PWSH
  end

  # Returns [parses?, error_report]
  def parse(script)
    require 'tempfile'
    Tempfile.create(['ast', '.ps1']) do |f|
      f.write(script)
      f.flush
      ENV['PSAST_FILE'] = f.path
      out = `#{PWSH} -NoProfile -Command '$tokens = $null; $errors = $null
        [System.Management.Automation.Language.Parser]::ParseInput(
          (Get-Content -Raw $env:PSAST_FILE), [ref]$tokens, [ref]$errors) | Out-Null
        $errors | ForEach-Object { "{0}:{1}: {2}" -f $_.Extent.StartLineNumber, $_.Extent.StartColumnNumber, $_.Message }
        exit [Math]::Min($errors.Count, 120)' 2>&1`
      [$CHILD_STATUS.success?, out.to_s.strip]
    end
  ensure
    ENV.delete('PSAST_FILE')
  end

  def assert_parses(name, script)
    ok, report = parse(script)

    assert ok, "PowerShell AST parse failed for #{name}:\n#{report}\n--- script ---\n#{script}"
  end

  def refute_parses(name, script)
    ok, = parse(script)

    refute ok, "expected the real PowerShell parser to reject #{name}"
  end

  # One shipped script per hazard class, walked whole: one scenario table,
  # so the walk stays one method (and one failure names one script).
  # rubocop:disable-next Metrics/MethodLength
  def test_generated_scripts_parse_with_the_real_parser
    require 'fog/hyperv'
    require 'fog/hyperv/compute/requests/get_scvmm_fabric'

    assert_parses 'BootOrder.build_attach_script',
                  Fog::Hyperv::Utils::BootOrder.build_attach_script(
                    path: 'C:\\ClusterStorage\\Volume1\\boot-disks\\host.example.com.iso',
                    secure_boot_template: 'MicrosoftUEFICertificateAuthority'
                  )
    assert_parses 'BootOrder.build_attach_script without a template',
                  Fog::Hyperv::Utils::BootOrder.build_attach_script(
                    path: 'C:\\Virtual Machines\\host.example.com.iso'
                  )
    assert_parses 'ClusterCapacity.build_read_script',
                  Fog::Hyperv::Utils::ClusterCapacity.build_read_script
    # The folder-proof read behind destroy(underlying:): the path rides as a
    # single-quoted literal, exactly as the proof renders it.
    assert_parses 'FolderProof::FOLDER_PROOF_SCRIPT',
                  format(Fog::Hyperv::Utils::FolderProof::FOLDER_PROOF_SCRIPT, path: "'C:\\VMs\\web1'")
    assert_parses 'ClusterRole.build_read_script',
                  Fog::Hyperv::Utils::ClusterRole.build_read_script(
                    # vm_id passes validate_role_identifier! — a canonical GUID,
                    # like every real caller. The 'mock-vm' this first named was
                    # never rejected only because the gate skipped wherever
                    # pwsh was absent; the first pwsh-backed run caught it.
                    vm_id: '1c51c4ee-df90-4cee-a9f7-218888711248'
                  )
    assert_parses 'FilePull.build_script',
                  Fog::Hyperv::Utils::FilePull.build_script(
                    url: 'https://foreman.example.com/unattended/bootdisk/x.iso?token=a-b_c.d',
                    path: 'C:\ClusterStorage\Volume1\Virtual Machines\x.iso.part',
                    # deadline: became a required keyword when the pull learned to
                    # beat its own clock; the AST call follows it. Seconds, as the
                    # request passes it.
                    deadline: 900,
                    sha256: 'ab' * 32,
                    size: 245_159_168
                  )
    # The the contract owners-write verdict script: the deleted-then-restored
    # powershell_if_condition_test.rb pins its shape; this parses it for real.
    assert_parses 'ClusterRoleOwners.build_owner_nodes_script',
                  Fog::Hyperv::Utils::ClusterRoleOwners.build_owner_nodes_script(
                    id: '1c51c4ee-df90-4cee-a9f7-218888711248', owner_nodes: %w[node-a node-b]
                  )

    # The wave-35a expansion: every remaining shipped script builder parses
    # with the real parser — the display page's one-script batch, the two
    # file-removal builders (the batched one now answers a locked file per
    # row instead of dying with it), and the role write/guard builders.
    assert_parses 'DisplaySummary.build_script',
                  Fog::Hyperv::Utils::DisplaySummary.build_script(
                    vm_id: '1c51c4ee-df90-4cee-a9f7-218888711248',
                    firmware_command: 'Get-VMFirmware',
                    firmware_fields: %i[secure_boot preferred_network_boot_protocol],
                    adapter_fields: %i[name mac_address vm_id],
                    drive_fields: %i[name path controller_type],
                    vhd_fields: %i[disk_identifier size],
                    vlan_fields: %i[operation_mode access_vlan_id],
                    security_fields: %i[tpm_enabled ksd_enabled]
                  )
    # The compound create's one script, minimal and fully loaded: every leg,
    # every step name, the FOG_ERROR catch.
    assert_parses 'VmCompound.build_create_script minimal',
                  Fog::Hyperv::Utils::VmCompound.build_create_script(
                    Fog::Hyperv::Utils::VmCompound.normalize!(name: 'vm1', path: 'C:\\VMs\\vm1')
                  )
    assert_parses 'VmCompound.build_create_script full',
                  Fog::Hyperv::Utils::VmCompound.build_create_script(
                    Fog::Hyperv::Utils::VmCompound.normalize!(
                      name: 'vm1', path: 'C:\\VMs\\vm1', generation: 2,
                      memory_startup: 2_147_483_648, memory_minimum: 1_073_741_824,
                      memory_maximum: 8_589_934_592, dynamic_memory_enabled: true,
                      processor_count: 4, notes: 'compound',
                      firmware_secure_boot: true, tpm_enabled: true,
                      network_adapters: [{ name: 'nic-1', switch_name: 'sw0',
                                           static_mac_address: '00155D0A0B0C',
                                           vlan_mode: 'Access', vlan_id: 20 },
                                         { vlan_mode: 'Trunk', allowed_vlan_ids: '10,20', native_vlan_id: 1 }],
                      hard_drives: [{ path: 'C:\\VMs\\vm1\\d1.vhdx', size_bytes: 536_870_912 }],
                      cluster_role: true, auto_failback: true, start: true
                    )
                  )
    assert_parses 'ContainedPath.build_file_removal_script',
                  Fog::Hyperv::Utils::ContainedPath.build_file_removal_script('C:\\VMs\\web1\\web1.vhdx')
    assert_parses 'ContainedPath.build_files_removal_script',
                  Fog::Hyperv::Utils::ContainedPath.build_files_removal_script(
                    ['C:\\VMs\\web1\\a.iso', 'C:\\VMs\\web1\\b.iso']
                  )
    assert_parses 'ClusterRole.build_removal_script',
                  Fog::Hyperv::Utils::ClusterRole.build_removal_script('1c51c4ee-df90-4cee-a9f7-218888711248')
    assert_parses 'ClusterRoleFailback.build_failback_script',
                  Fog::Hyperv::Utils::ClusterRoleFailback.build_failback_script(
                    id: '1c51c4ee-df90-4cee-a9f7-218888711248', enabled: true
                  )
    assert_parses 'ClusterRole.build_node_identity_guard',
                  Fog::Hyperv::Utils::ClusterRole.build_node_identity_guard('hv01.example.com')

    # The convert compound and the media dance in their hostile forms: the
    # quote and the $(...) inside the arguments are the point, and the
    # fragments ride the prelude their scripts expect.
    assert_parses 'NicConvert.build_script with hostile id and switch',
                  Fog::Hyperv::Utils::NicConvert.build_script(
                    id: "Microsoft:1'$(calc)", switch_name: "Corp's Switch"
                  ).prepend("$VM = $null\n")
    assert_parses 'NicConvert.build_script with no caller-named switch',
                  Fog::Hyperv::Utils::NicConvert.build_script(id: 'Microsoft:1', switch_name: nil)
                                                .prepend("$VM = $null\n")
    # The connect-by-id command rides the variable the script binds, rendered
    # through the same composer that ships it (skip_json: no JSON tail).
    connect_offline = Class.new(Fog::Hyperv::Compute::Real) do
      def connect(_endpoint = nil)
        nil
      end
    end.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
            hyperv_username: 'test',
            hyperv_password: 'test')

    # The offline connection cannot answer the version probe — its connect stub
    # answers nil, and the probe dials through it — so the version rides the
    # call explicitly, the way a caller on a live shell's cached probe would.
    assert_parses 'connect_vm_network_adapter by switch_id',
                  connect_offline.send(:build_pscall, '$NIC | Connect-VMNetworkAdapter -VMSwitch $Switch',
                                       _to_json: false, _ps_version: 5).join("\n")
    assert_parses 'DvdMedia.media_dance with media',
                  Fog::Hyperv::Utils::DvdMedia.media_dance("'C:\\VMs\\a[1].iso'", request: 'set_vm_dvd_drive')
                                              .prepend("$VM = $null; $DVD = $null\n")
    assert_parses 'DvdMedia.media_dance ejecting',
                  Fog::Hyperv::Utils::DvdMedia.media_dance('$null', request: 'eject_vm_dvd_drive')
                                              .prepend("$VM = $null; $DVD = $null\n")
    assert_parses 'DvdMedia.media_dance with -AllowUnverifiedPaths',
                  Fog::Hyperv::Utils::DvdMedia.media_dance("'C:\\VMs\\boot.iso'", request: 'set_vm_dvd_drive',
                                                                                  allow_unverified: true)
                                              .prepend("$VM = $null; $DVD = $null\n")
    assert_parses 'VhdChildGuard.scan_half',
                  Fog::Hyperv::Utils::VhdChildGuard.scan_half
                                                   .prepend("$fogTarget = 'C:\\VMs\\a[1].vhdx'\n$fogDir = 'C:\\VMs'\n")
    # The two deletion builders are pure string work on the models. This AST
    # file is the one place the private-builder reach is permitted; teardown_
    # script is private, and the reach is noted as the private-builder
    # exception in this file's header.
    assert_parses 'Vhd#build_removal_script with the folder arm',
                  Fog::Hyperv::Compute::Vhd.new.build_removal_script('C:\\VMs\\a[1].vhdx', 'C:\\VMs\\a[1]',
                                                                     clean_folder: true)
    assert_parses 'Vhd#build_removal_script without the folder arm',
                  Fog::Hyperv::Compute::Vhd.new.build_removal_script('C:\\VMs\\a[1].vhdx', 'C:\\VMs\\a[1]',
                                                                     clean_folder: false)
    assert_parses 'Server#teardown_script with two disks and the folder',
                  Fog::Hyperv::Compute::Server.new(
                    id: '1c51c4ee-df90-4cee-a9f7-218888711248', path: 'C:\\VMs\\web[1]'
                  ).send(:teardown_script, ['C:\\VMs\\web[1]\\a[1].vhdx', 'C:\\VMs\\web[1]\\b.vhdx'], true, false)
    assert_parses 'Server#teardown_script fully fused with the cluster role',
                  Fog::Hyperv::Compute::Server.new(
                    id: '1c51c4ee-df90-4cee-a9f7-218888711248', path: 'C:\\VMs\\web[1]',
                    name: 'web1'
                  ).send(:teardown_script, ['C:\\VMs\\web[1]\\a[1].vhdx'], true, true)

    # The SCVMM seam's composed scripts: the envelope around the server probe,
    # the full fabric, a filtered fabric (clusters + csvs — the shared read),
    # and the D3 lookup, including a hostile id. The private fabric builders
    # ride the send reach this file's header documents; the zero-Add-Type rule
    # is asserted in scvmm_test — here the real parser proves the composition.
    scvmm_server = 'scvmm.example.com'
    scvmm_offline = Class.new(Fog::Hyperv::Compute::Real) do
      def connect(_endpoint = nil)
        nil
      end
    end.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test',
      hyperv_management_mode: :scvmm
    )

    assert_parses 'Scvmm.wrap_script around the server-info body',
                  Fog::Hyperv::Utils::Scvmm.wrap_script(
                    Fog::Hyperv::Utils::Scvmm.server_info_body(server: scvmm_server),
                    server: scvmm_server, port: 8100
                  )
    assert_parses 'Scvmm.wrap_script around the full fabric',
                  Fog::Hyperv::Utils::Scvmm.wrap_script(
                    scvmm_offline.send(:scvmm_fabric_body, Fog::Hyperv::Utils::Scvmm::SECTIONS),
                    server: scvmm_server, port: 8100
                  )
    assert_parses 'Scvmm.wrap_script around a filtered fabric (clusters + csvs)',
                  Fog::Hyperv::Utils::Scvmm.wrap_script(
                    scvmm_offline.send(:scvmm_fabric_body, %i[clusters csvs]),
                    server: scvmm_server, port: 8100
                  )
    assert_parses 'Scvmm.wrap_script around the D3 vm lookup',
                  Fog::Hyperv::Utils::Scvmm.wrap_script(
                    Fog::Hyperv::Utils::Scvmm.vm_lookup_snippet(
                      id: '1c51c4ee-df90-4cee-a9f7-218888711248'
                    ),
                    server: scvmm_server, port: 8100
                  )
    assert_parses 'Scvmm.vm_lookup_snippet with a hostile id',
                  Fog::Hyperv::Utils::Scvmm.vm_lookup_snippet(id: "guid'with quote")

    # The SCVMM request surface: every composed script parses with the real
    # parser. The recording client captures exactly what the wire receives —
    # the wrapped envelope around each request's body — so this is the shipped
    # composition, not a re-derivation of it.
    # The registration is an array of [path, name] pairs, not a hash — the
    # destructuring below is the registry's own shape.
    # rubocop:disable-next Style/HashEachMethods
    Fog::Hyperv::Compute.requests.each do |_path, name|
      require "fog/hyperv/compute/requests/#{name}"
    end
    require_relative '../../support/recording_client'
    ast_client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test',
      hyperv_management_mode: :scvmm
    )
    ast_client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('{}', '', 0)
    ast_vm = '1c51c4ee-df90-4cee-a9f7-218888711248'
    {
      'vm listing' => -> { ast_client.get_scvmm_vm },
      'vm lookup' => -> { ast_client.get_scvmm_vm(id: ast_vm) },
      'display summary' => -> { ast_client.get_scvmm_vm_display_summary(id: ast_vm) },
      'childless create' => -> { ast_client.new_scvmm_vm(name: 'x', vm_host: 'h', path: 'p') },
      'template create with children' => lambda do
        ast_client.new_scvmm_vm(
          name: 'x', vm_template: 't', vm_host: 'h', path: 'p', generation: nil,
          network_adapters: [{ vm_network: 'n', vm_subnet: 's', logical_switch: 'ls', port_classification: 'pc',
                               ipv4_address_pool: 'p4' }],
          hard_drives: [{ bus: 0, lun: 1, controller_type: 'SCSI', path: 'C:\\', file_name: 'x.vhdx',
                          size: 1_048_576, storage_classification: 'sc' }],
          hardware_profile: 'hp', secure_boot_template: 'MicrosoftUEFICertificateAuthority',
          secure_boot_enabled: true, description: 'd', memory: 4096, cpu_count: 2
        )
      end,
      'rated create' => -> { ast_client.new_scvmm_vm(name: 'x', cloud: 'lab-cloud', path: 'p') },
      'edit' => lambda {
        ast_client.set_scvmm_vm(id: ast_vm, name: 'x', memory: 1, cpu_count: 2,
                                description: 'd', secure_boot_template: 't', secure_boot_enabled: false,
                                cloud: 'c')
      },
      'remove' => -> { ast_client.remove_scvmm_vm(id: ast_vm, force: true, delete_vhd: true) },
      'start' => -> { ast_client.start_scvmm_vm(id: ast_vm) },
      'stop' => -> { ast_client.stop_scvmm_vm(id: ast_vm, turn_off: true) },
      'restart' => -> { ast_client.restart_scvmm_vm(id: ast_vm) },
      'refresh' => -> { ast_client.refresh_scvmm_vm(id: ast_vm) },
      'job read' => -> { ast_client.get_scvmm_job(id: '416e49fd-28dd-413c-9743-aa3e69e4807d') },
      'nic add' => lambda {
        ast_client.add_scvmm_vm_network_adapter(id: ast_vm, vm_network: 'n', vlans_enabled: true,
                                                vlan_id: 1, mac_address: '00-16-D3-CC-00-1A',
                                                mac_address_type: 'Static')
      },
      'nic set' => lambda {
        ast_client.set_scvmm_vm_network_adapter(id: ast_vm, network_adapter_id: 'nic',
                                                mac_address: '00-16-D3-CC-00-1A',
                                                mac_address_type: 'Static')
      },
      'nic remove' => -> { ast_client.remove_scvmm_vm_network_adapter(id: ast_vm, network_adapter_id: 'nic') },
      'mac grant' => lambda {
        ast_client.grant_scvmm_mac_address(id: ast_vm, network_adapter_id: 'nic',
                                           mac_address_pool: 'pool')
      },
      'ip grant' => lambda {
        ast_client.grant_scvmm_ip_address(id: ast_vm, network_adapter_id: 'nic',
                                          ip_address_pool: 'pool', ip_address: '192.0.2.55')
      },
      'ip revoke' => lambda {
        ast_client.revoke_scvmm_ip_address(id: ast_vm, network_adapter_id: 'nic',
                                           ip_address: '192.0.2.55')
      },
      'disk add' => lambda {
        ast_client.add_scvmm_vm_hard_disk_drive(id: ast_vm, bus: 0, lun: 0, path: 'p',
                                                file_name: 'd.vhdx', size: 1_048_576)
      },
      'disk remove' => -> { ast_client.remove_scvmm_vm_hard_disk_drive(id: ast_vm, hard_disk_drive_id: 'd') },
      'disk expand' => lambda {
        ast_client.expand_scvmm_vm_hard_disk_drive(id: ast_vm, hard_disk_drive_id: 'd',
                                                   size: 1_073_741_824)
      },
      'device edit' => lambda {
        ast_client.edit_scvmm_vm_devices(
          id: ast_vm, storage_classification: 'sc',
          network_adapters: [{ action: 'remove', network_adapter_id: 'nic-1', revoke_ip_addresses: ['192.0.2.55'] },
                             { action: 'set', network_adapter_id: 'nic-2', vm_network: 'n', vlans_enabled: true, vlan_id: 1 },
                             { action: 'add', vm_network: 'n', mac_address_pool: 'p', ipv4_address_pool: 'p4' }],
          hard_drives: [{ action: 'remove', hard_disk_drive_id: 'd1' },
                        { action: 'expand', hard_disk_drive_id: 'd2', size: 1_073_741_824 },
                        { action: 'add', bus: 0, lun: 1, file_name: "it's.vhdx", size: 1_048_576 }]
        )
      }
    }.each do |name, call|
      ast_client.recorded_shells.clear
      call.call

      assert_parses "the #{name} script", ast_client.recorded_shells.last[1]
    end
  end

  # Static hazard corpus: the shapes that broke before .
  def test_hazard_shapes_are_caught
    refute_parses 'if missing parens', 'if -eq $true { "x" }'
    refute_parses 'unterminated string', "Write-Output 'oops"
    refute_parses 'dangling comparison after if-condition',
                  "if ((A) -join '|') -eq ((B) -join '|') { 'applied' } else { 'refused' }"
  end

  # Extra PowerShell to parse, named by the caller (e.g. a lab's host-prep
  # scripts). Opt-in through EXTRA_PS_DIR so this upstream-bound repo carries no
  # path into a private sibling checkout.
  def test_extra_powershell_dir_parses_when_given
    dir = ENV.fetch('EXTRA_PS_DIR', '')
    skip 'EXTRA_PS_DIR not set' if dir.empty?
    skip "EXTRA_PS_DIR #{dir} does not exist" unless Dir.exist?(dir)

    Dir[File.join(dir, '*.ps1')].each do |path|
      assert_parses File.basename(path), File.read(path)
    end
  end
end
