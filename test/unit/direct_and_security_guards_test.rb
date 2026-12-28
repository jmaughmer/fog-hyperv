# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/models/integration_service'
require 'fog/hyperv/compute/models/server'
require 'fog/hyperv/compute/models/servers'
require_relative '../support/recording_client'

# Pins Collection#get miss classification, Hypervenumarray falsy values, unified CSV root
# protection (including renamed CSV folders), ContainedPath drive roots, and URL credential rejection.
class UnitDirectAndSecurityGuardsTest < Minitest::Test
  VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  SHA = 'a' * 64

  def build_client
    TestSupport::RecordingClient.new(
      hyperv_endpoint: 'https://workgroup.example.com:5986/wsman',
      hyperv_username: 'hvadmin',
      hyperv_password: 'secret'
    )
  end

  def test_collection_get_maps_a_stderr_miss_to_not_found
    [0, 1].each do |code|
      service = Object.new
      service.define_singleton_method(:get_vm) do |**_args|
        out = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('', 'Hyper-V was unable to find a virtual machine.', code)
        raise Fog::Hyperv::Errors::PSError.new(out, 'Get-VM')
      end

      collection = Fog::Hyperv::Compute::Servers.new(service: service)
      assert_raises(Fog::Errors::NotFound, "exit code #{code}") { collection.get(VM_ID) }
    end
  end

  def test_collection_get_does_not_take_normal_output_or_another_exit_code_for_a_miss
    miss = 'Hyper-V was unable to find a virtual machine.'
    unrelated = "No logon server answered.\nThe session was closed.\nAnother node is found"
    [[miss, '', 1], ['', miss, 2], ['', unrelated, 1]].each do |stdout, stderr, code|
      service = Object.new
      service.define_singleton_method(:get_vm) do |**_args|
        out = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(stdout, stderr, code)
        raise Fog::Hyperv::Errors::PSError.new(out, 'Get-VM')
      end

      collection = Fog::Hyperv::Compute::Servers.new(service: service)
      assert_raises(Fog::Hyperv::Errors::PSError, "exit code #{code}") { collection.get(VM_ID) }
    end
  end

  def test_hypervenumarray_keeps_false_entries_and_drops_only_nil
    service = Fog::Hyperv::Compute::IntegrationService.new
    service.operational_status = [nil, :Ok, :Degraded]

    assert_equal %i[Ok Degraded], service.operational_status

    # false is not a known status, so it must be refused and not dropped.
    assert_raises(Fog::Hyperv::Errors::ServiceError) { service.operational_status = [false] }
  end

  def test_destructive_path_and_folder_proof_both_refuse_renamed_csv_roots
    [
      'C:\\',
      'C:\\ClusterStorage',
      'C:\\ClusterStorage\\Volume1',
      'C:\\ClusterStorage\\Gold-SSD',
      'C:\\ClusterStorage\\Gold-SSD\\'
    ].each do |root|
      assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath, "DestructivePath must refuse #{root}") do
        Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(root, 'test')
      end
      assert_raises(Fog::Hyperv::Errors::UnsafeDeletion, "FolderProof must refuse #{root}") do
        Fog::Hyperv::Utils::FolderProof.refuse_root!(root)
      end
    end

    safe_child = 'C:\\ClusterStorage\\Gold-SSD\\vm1\\disk.vhdx'

    assert_equal safe_child, Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(safe_child, 'test')

    # Not a cluster volume: only a folder with this name somewhere else.
    other = 'D:\\backup\\ClusterStorage\\vm1'

    assert_equal other, Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(other, 'test')
  end

  def test_contained_path_preserves_drive_root_backslash
    assert_equal 'D:\\', Fog::Hyperv::Utils::ContainedPath.normalize('D:\\')
    assert_equal 'D:\\', Fog::Hyperv::Utils::ContainedPath.normalize('d:/')
    assert Fog::Hyperv::Utils::ContainedPath.contained?('D:\\boot.iso', 'D:\\')
    assert Fog::Hyperv::Utils::ContainedPath.contained?('D:\\', 'D:\\')
    refute Fog::Hyperv::Utils::ContainedPath.contained?('E:\\boot.iso', 'D:\\')
  end

  def test_fetch_url_to_path_refuses_embedded_credentials_and_winrm_redacts_them
    client = build_client
    error = assert_raises(ArgumentError) do
      client.fetch_url_to_path(
        url: 'https://user:supersecret@foreman.example.com/bootdisk-pull/abc.iso',
        path: 'C:\\VMs\\boot.iso',
        sha256: SHA,
        size: 1024
      )
    end
    refute_includes error.message, 'supersecret'
    assert_empty client.recorded_shells

    redacted = Fog::Hyperv::Utils::Winrm.redact_script_secrets(
      "https://user:supersecret@foreman.example.com/bootdisk-pull/#{'a' * 32}.iso"
    )

    refute_includes redacted, 'supersecret'
    assert_includes redacted, 'https://[REDACTED]@foreman.example.com/bootdisk-pull/[REDACTED].iso'
  end

  def test_decode_json_body_and_blank_node_helpers
    assert_equal({ foo_bar: 1 }, Fog::Hyperv.decode_json_body!('{"FooBar":1}', 'test read'))
    assert_raises(Fog::Hyperv::Errors::ServiceError) { Fog::Hyperv.decode_json_body!('  ', 'test read') }
    assert_raises(Fog::Hyperv::Errors::ServiceError) { Fog::Hyperv.decode_json_body!('{bad', 'test read') }

    assert Fog::Hyperv::Utils::ClusterRole.blank_node?(nil)
    assert Fog::Hyperv::Utils::ClusterRole.blank_node?('  ')
    assert Fog::Hyperv::Utils::ClusterRole.blank_node?([])
    refute Fog::Hyperv::Utils::ClusterRole.blank_node?('node1')
  end
end
