# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/switch'
require 'fog/hyperv/compute/models/com_port'
require 'fog/hyperv/compute/models/network_adapter'

# A service that answers nothing (empty stdout decodes as nil) used to crash
# the merge: fog-core walks the attribute Hash it is handed, and nil has no
# walk. The central merge normalizes nil to an empty answer, and the models
# that edit the incoming Hash dup it first — a rowless answer is not a
# licence to rewrite the caller's Hash either.
class UnitMergeNilTest < Minitest::Test
  # Every writer answers nothing — the rowless-answer shape.
  class NilAnswerService
    attr_reader :calls

    # The mode predicate every fog client answers; the double stands in for a
    # direct-mode client.
    def scvmm?
      false
    end

    def initialize(answer = {})
      @answer = answer
      @calls = []
    end

    def set_vm_switch(**args)
      @calls << args
      @answer
    end

    def get_vm_com_port(**args)
      @calls << args
      @answer
    end

    def set_vm_network_adapter(**args)
      @calls << args
      nil
    end
  end

  def test_a_switch_update_answered_with_nothing_merges_as_empty
    service = NilAnswerService.new(nil)
    sw = Fog::Hyperv::Compute::Switch.new(service: service, id: 'sw-1',
                                          computer_name: 'HOST01.example.com', name: 'vSwitch', notes: 'old')

    sw.notes = 'new'
    sw.update

    assert_equal 1, service.calls.size, 'the write still rode; only its merge was empty'
  end

  def test_a_model_merge_does_not_rewrite_the_callers_hash
    held = { path: '' }
    service = NilAnswerService.new(held)
    port = Fog::Hyperv::Compute::ComPort.new(service: service, id: 'com-1', vm_id: 'VM-1', name: 'COM 1')

    port.reload

    assert_nil port.path, 'the empty-path normalization still rides the model'
    assert_equal({ path: '' }, held, 'the Hash the service answered keeps the shape the host sent')
  end

  def test_the_adapter_update_merges_a_nothing_answer_without_crashing
    service = NilAnswerService.new
    nic = Fog::Hyperv::Compute::NetworkAdapter.new(
      service: service, id: 'OLD-1', vm_id: 'VM-1', computer_name: 'HOST01.example.com',
      is_management_os: false, name: 'Network Adapter', is_legacy: false,
      dynamic_mac_address_enabled: true, mac_address_spoofing: 1
    )

    nic.mac_address_spoofing = 0
    nic.update

    assert_equal 1, service.calls.size, 'the set rode; its nothing-answer merged as empty'
  end
end
