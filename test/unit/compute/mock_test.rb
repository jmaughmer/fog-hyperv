# frozen_string_literal: true

require 'test_helper'

# Most requests have no Mock of their own: Fog::Hyperv::Compute::Mock answers them
# through method_missing, from mock_files/<request>.json. That path was passing the
# arguments along as a positional Hash to a method that takes keywords, so every one
# of those requests raised "wrong number of arguments (given 1, expected 0)" under
# Fog.mock! — including the ones the cluster models go through.
class UnitMockTest < Minitest::Test
  def setup
    Fog.mock!
    @client = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')
  end

  def teardown
    Fog.unmock!
  end

  # Get-VMHost has no Mock implementation, only a fixture
  def test_a_request_without_a_mock_of_its_own_answers_from_its_fixture
    host = @client.hosts.first

    assert_equal 'MOCK-HOST', host.name
    assert_equal 'C:\\Hyper-V', host.virtual_machine_path
  end

  # _return_fields is what the collections ask for: Get-VMHost's fixture carries far
  # more properties than the model declares, and the mock has to slice them or a
  # model ends up holding fields nobody declared
  def test_the_fixture_is_cut_down_to_the_requested_fields
    host = @client.hosts.first
    declared = Fog::Hyperv::Compute::Host.attributes

    assert_includes host.attributes.keys, :name
    refute_includes host.attributes.keys, :fibre_channel_wwnn
    assert host.attributes.keys.all? { |field| declared.include?(field) }
  end

  def test_an_unknown_request_still_raises_no_method_error
    assert_raises NoMethodError do
      @client.this_request_does_not_exist
    end
  end

  # Get-VMHost has no name filter: -ComputerName says which machine the call runs
  # against, and that machine answers with itself. A cluster asking after each of its
  # nodes in turn depends on that, or a two-node cluster reads as one host twice.
  def test_a_host_asked_about_by_name_answers_for_that_machine_only
    assert_equal %w[MOCK-HOST MOCK-NODE2], @client.hosts.all.map(&:name)
    assert_equal 'MOCK-NODE2', @client.hosts.get('MOCK-NODE2').name
    assert_equal 'MOCK-NODE2', @client.hosts.get('mock-node2').name
    assert_equal 'C:\\ClusterStorage\\Volume1\\VirtualHardDisks',
                 @client.hosts.get('MOCK-NODE2').virtual_hard_disk_path
    assert_raises(Fog::Errors::NotFound) { @client.hosts.get('MOCK-NODE3') }
  end

  # Fixture dispatch names itself from the CALLING FRAME, not from a
  # caller string parsed between backticks. Ruby 3.4 switched those strings to
  # 'Class#method' quoting while the old branch only changed format at 4.0, so
  # on 3.4 every caller-derived read died on nil before reaching its fixture.
  # method_missing passes _method: explicitly, so a green fixture read alone
  # never exercises this path — the helper below is deliberately named after a
  # fixture and calls WITHOUT _method:. A caller naming no fixture must say so
  # through the frame it came from as well.
  def test_the_calling_frame_names_the_fixture
    assert_equal 'MOCK-HOST', get_vm_host.first[:name]
  end

  def test_a_caller_naming_no_fixture_raises_for_that_name
    error = assert_raises(Fog::Errors::MockNotImplemented) { @client.send(:handle_mock_response) }
    assert_includes error.message, 'test_a_caller_naming_no_fixture_raises_for_that_name.json'
  end

  # Named after mock_files/get_vm_host.json on purpose: the frame name is what
  # the dispatch resolves.
  # rubocop:disable-next Naming/AccessorMethodName -- the frame name IS the fixture
  def get_vm_host
    @client.send(:handle_mock_response)
  end

  # --- the direct exercise of the caller-derived resolution --------------------
  #
  # The frame tests above still resolve through whatever caller-string format
  # the HOST Ruby emits, so on a pre-3.4 runner they would also pass against
  # the old regex parse — they pin the behavior, not the mechanism. These stub
  # caller_locations itself: the resolution must come from the frame LABEL on
  # every supported Ruby, never from parsing a caller string (the old code
  # ignored the stub, read the real test-method frame, and named the wrong
  # fixture on any Ruby at all). FakeFrame carries a label and no string form,
  # because a string is exactly what must no longer be read.
  FakeFrame = Struct.new(:base_label)

  def test_the_fixture_comes_from_the_frame_label_not_a_parsed_caller_string
    frames = [FakeFrame.new('get_cluster')]

    answer = @client.stub(:caller_locations, ->(*_args) { frames }) do
      @client.send(:handle_mock_response)
    end

    refute_empty answer, 'get_cluster.json must ride the label alone'
  end

  # The format fact the fix exists for, pinned: 3.4 quotes 'Class#method' and
  # the old backtick regex sees nothing, so nil[1..-2] was the whole 3.4 Mock
  # outage. If a future Ruby changes the backtrace format again this assertion
  # stays true of the QUOTED form regardless — base_label is format-free.
  def test_the_old_parse_could_never_read_a_3_4_frame_string
    frame34 = "lib/fog/hyperv/compute.rb:418:in 'Fog::Hyperv::Compute::Mock#servers'"

    assert_nil frame34[/`.*'/], 'the 3.4 frame carries no backtick: the old parse read nil'
    assert_equal 'servers', "`servers'".slice(/`.*'/)[1..-2],
                 'the pre-3.4 form the old parse was written against still parses'
  end

  # Shared#requires was the same bug class sitting beside the fixed dispatch:
  # on 3.4 a missing option raised NoMethodError on nil instead of the
  # ArgumentError naming the option. Same stub, same proof: the message names
  # the LABEL, not the real frame the old parse would have read.
  def test_missing_arguments_raise_the_argument_error_named_from_the_label
    error = assert_raises ArgumentError do
      @client.stub(:caller_locations, ->(*_args) { [FakeFrame.new('add_vm_dvd_drive')] }) do
        @client.send(:requires, {}, :id, :vm_id)
      end
    end

    assert_includes error.message, 'add_vm_dvd_drive'
    assert_includes error.message, 'id'
    assert_includes error.message, 'vm_id'
  end

  # The SCVMM server probe ships no Mock method of its own: the method_missing
  # path answers it from its fixture exactly like the cluster reads do, which
  # is what lets a mocked SCVMM client answer valid? with no machine behind it.
  def test_the_scvmm_server_probe_answers_from_its_fixture_through_method_missing
    client = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test',
                              hyperv_management_mode: :scvmm)

    info = client.get_scvmm_server_info

    assert_equal 'scvmm.example.com', info[:name]
    refute_empty info[:product_version], 'the fixture carries a product version'
  end
end
