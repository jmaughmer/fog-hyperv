# frozen_string_literal: true

require 'test_helper'
require 'rbconfig'
require 'open3'

# Every request file must be declared or excused: a request file only EXISTS
# once the service DECLARES it. fog-core's Service#require_requests_and_mock
# walks the list built by the `request :name` DSL and requires exactly those
# files, so an undeclared request file is dead weight on a real install: no
# method on Real, no Mock answer, and respond_to? says false.
#
# Mechanism note: fog-core would define a raise-on-call placeholder for a
# declared request with no Mock method, but this fork's Mock.self.method_defined?
# override answers truthy for every DECLARED name, so fog-core takes its
# mocked_requests branch and the placeholder never runs here. The real mock
# answer path is the fork's own Mock#method_missing -> handle_mock_response,
# which raises Fog::Errors::MockNotImplemented for a request with no fixture.
#
# The probes below must not trust the IN-PROCESS class: the Rakefile loads
# every test file before running any test, so by the time a test executes the
# siblings' requires have already defined these methods regardless of any
# declaration. The disk-vs-declared and subprocess tests are immune; the mock
# test passes because the fork's mock responder derives respond_to? from the
# declared list too.
class UnitRequestRegistrationTest < Minitest::Test
  # The request files this repo added after upstream.
  FORK_REQUESTS = %i[
    add_scvmm_vm_hard_disk_drive
    add_scvmm_vm_network_adapter
    attach_vm_boot_dvd
    convert_vm_network_adapter
    edit_scvmm_vm_devices
    eject_vm_dvd_drive
    expand_scvmm_vm_hard_disk_drive
    fetch_url_to_path
    finish_scvmm_vm
    get_scvmm_fabric
    get_scvmm_job
    get_scvmm_server_info
    get_scvmm_vm
    get_scvmm_vm_checkpoints
    get_scvmm_vm_display_summary
    grant_scvmm_ip_address
    grant_scvmm_mac_address
    get_vm_checkpoints
    get_vm_states
    new_scvmm_vm
    new_vm_compound
    refresh_scvmm_vm
    remove_file
    remove_files
    remove_scvmm_vm
    remove_scvmm_vm_checkpoint
    remove_scvmm_vm_hard_disk_drive
    remove_scvmm_vm_network_adapter
    remove_vm_checkpoint
    restart_scvmm_vm
    revoke_scvmm_ip_address
    set_scvmm_vm
    set_scvmm_vm_network_adapter
    start_scvmm_vm
    stop_scvmm_vm
  ].freeze

  # Request files deliberately NOT declared. With no undeclared files left,
  # recording the (empty) exception HERE is what makes the disk-vs-declared
  # test a statement of policy rather than an accident — adding one must be a
  # decision, same as joining a capability word on the plugin's opt-in side.
  KNOWN_UNDECLARED = [].freeze

  def request_files_on_disk
    Dir[File.expand_path('../../../lib/fog/hyperv/compute/requests/*.rb', __dir__)]
      .map { |file| File.basename(file, '.rb').to_sym }
  end

  def declared_requests
    Fog::Hyperv::Compute.requests.map { |_path, name| name }
  end

  def test_service_declares_every_request_file_this_repo_added
    missing = FORK_REQUESTS.reject { |name| declared_requests.include?(name) }

    assert_empty missing,
                 'these request files exist under compute/requests but no `request :name` in ' \
                 'compute.rb declares them, so fog-core never requires them and no client gains them'
  end

  def test_every_request_file_on_disk_is_declared_or_excused
    # The review fold: FORK_REQUESTS alone cannot catch the NEXT forgotten
    # declaration, because it is a hand-kept list. This one compares the
    # directory to the service's own list, so a sixth request file that
    # forgets its `request :` line fails here without touching any list.
    undeclared = request_files_on_disk - declared_requests - KNOWN_UNDECLARED

    assert_empty undeclared,
                 'request files exist that fog-core will never load and that KNOWN_UNDECLARED ' \
                 'does not excuse: add `request :name` to compute.rb or add the file to the ' \
                 'excused list with a reason'
  end

  def test_a_mock_built_client_answers_to_every_declared_request
    # What this proves is DECLARATION, not a usable mock: none of these files
    # ships a Mock method or a mock file, so a CALL answers
    # Fog::Errors::MockNotImplemented from this fork's handle_mock_response
    # ('No mocked data for ...'), not from fog-core's placeholder branch - the
    # fork's Mock.self.method_defined? override keeps fog-core off that branch
    # entirely. Under Fog.mock! respond_to? is true for declared names either
    # way; mock-mode consumers must not read this as a working fake (the PR
    # body says the same).
    was_mocking = Fog.mocking?
    Fog.mock!
    client = Fog::Compute.new(provider: :hyperv, hyperv_username: 'u', hyperv_password: 'p')
    unanswered = FORK_REQUESTS.reject { |name| client.respond_to?(name) }

    assert_empty unanswered,
                 'a mocked client does not answer to these requests: respond_to? on the mock ' \
                 'follows the declared list via the fork method_missing and ' \
                 'respond_to_missing? overrides, and these were not declared'
  ensure
    Fog.unmock! unless was_mocking
  end

  def test_a_clean_process_sees_the_methods_on_a_real_client
    # NOTE: the in-process Real class is NOT trustworthy here —
    # sibling test files require these request files directly, so by suite
    # time Real has the methods whether or not the service declares them.
    # A consumer's process is clean, so this probe is a subprocess: fog-core
    # loads the service from scratch, exactly as an installed gem does for
    # the plugin's respond_to? gates, and the subprocess is pinned to THIS
    # tree by an absolute -I of this repo's lib. Non-mocked build:
    # Real#initialize composes the WinRM endpoint eagerly, so the client is
    # given a host; construction DOES attempt a WinRM discovery round trip against that
    # fake host and the rescue swallows its failure, so expect a brief stall on
    # networks that blackhole the attempt; the test still sends no request.
    script = <<~RUBY
      require 'fog/hyperv'
      client = Fog::Compute.new(provider: :hyperv, hyperv_username: 'u', hyperv_password: 'p',
                                hyperv_host: 'labnode.example.com')
      silent = %w[#{FORK_REQUESTS.join(' ')}].reject do |name|
        client.respond_to?(name) && Fog::Hyperv::Compute::Real.method_defined?(name)
      end
      puts silent.join(',')
    RUBY
    lib = File.expand_path('../../../lib', __dir__)
    out, err, status = Open3.capture3(RbConfig.ruby, "-I#{lib}", '-e', script)

    assert_predicate status, :success?, "clean process failed to build the client: #{err}"
    assert_empty out.strip,
                 'a freshly built client never gained these methods: require_requests_and_mock ' \
                 'only requires requests the service declares, and these files were never declared'
  end
end
