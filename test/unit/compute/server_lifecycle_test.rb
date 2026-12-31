# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/server'
require 'fog/hyperv/compute/models/bios'

# The Server lifecycle the WAN budget and the interface contract pin: what
# create/update project, what they answer, and what the model keeps. The fake
# answers EXACTLY the projected fields — the way Select-Object does on the
# wire — so a projection that drops a non-wire knob is a knob the answer
# cannot erase.
class UnitServerLifecycleTest < Minitest::Test
  class RecordingServerService
    attr_reader :calls
    attr_accessor :create_row, :update_row, :get_row

    # The mode predicate every fog client answers; the double stands in for a
    # direct-mode client.
    def scvmm?
      false
    end

    def initialize
      @calls = []
    end

    %i[new_vm set_vm get_vm].each do |verb|
      define_method verb do |**args|
        @calls << [verb, args]
        row = case verb
              when :new_vm then create_row
              when :set_vm then update_row || create_row
              else get_row || create_row
              end
        project(row, args[:_return_fields])
      end
    end

    def verbs
      calls.map(&:first)
    end

    def args_for(verb)
      calls.assoc(verb)&.last
    end

    private

    # Select-Object semantics: an unasked property is absent from the answer.
    def project(row, fields)
      return row.dup if fields.nil?

      row.slice(*fields)
    end
  end

  PLACEMENT = 'C:\\ClusterStorage\\Volume1'
  ROW = {
    id: '1c51c4ee-df90-4cee-a9f7-218888711248', name: 'testvm',
    computer_name: 'HOST01.example.com', generation: 2, state: :Off,
    placement_path: nil, processor_count: 1, notes: '',
    memory_startup: 536_870_912, memory_minimum: 536_870_912,
    memory_maximum: 17_179_869_184, dynamic_memory_enabled: false
  }.freeze

  def loaded(service, **over)
    Fog::Hyperv::Compute::Server.new(service: service, id: ROW[:id], name: 'testvm',
                                     computer_name: 'HOST01.example.com', **over)
  end

  def test_create_never_projects_the_non_wire_knobs_and_keeps_a_local_placement
    service = RecordingServerService.new
    service.create_row = ROW.dup
    server = Fog::Hyperv::Compute::Server.new(service: service, name: 'testvm', placement_path: PLACEMENT)
    server.create

    refute_includes service.args_for(:new_vm)[:_return_fields], :placement_path,
                    'the create projection drops the non-wire knobs the reload projection already drops'
    assert_equal PLACEMENT, server.placement_path,
                 'the host is never asked for placement, so its answer cannot erase the local value'
  end

  # The association-save loop iterates what create was handed — but a has_one
  # association holds a MODEL, not a collection: calling .select on it raised
  # NoMethodError, so a BIOS/security assigned before the create crashed the
  # create. The loop skips what it cannot iterate.
  def test_create_skips_a_has_one_association_set_before_it
    service = RecordingServerService.new
    service.create_row = ROW.dup
    server = Fog::Hyperv::Compute::Server.new(service: service, name: 'testvm')
    server.associations[:bios] = Fog::Hyperv::Compute::Bios.new(service: service, vm_id: ROW[:id])

    server.create

    assert service.args_for(:new_vm), 'the create itself still ran'
  end

  def test_create_applies_processors_and_notes_after_the_machine_exists
    service = RecordingServerService.new
    service.create_row = ROW.dup
    server = Fog::Hyperv::Compute::Server.new(service: service, name: 'testvm', processor_count: 2, notes: 'x')

    server.create

    changes = service.args_for(:set_vm)

    assert_equal 2, changes[:processor_count]
    assert_equal 'x', changes[:notes]
  end

  def test_update_never_projects_the_non_wire_knobs_and_keeps_a_local_placement
    service = RecordingServerService.new
    service.create_row = ROW.dup
    service.update_row = ROW.merge(notes: 'edited')
    server = loaded(service, placement_path: PLACEMENT)
    server.notes = 'edited'
    server.update

    refute_includes service.args_for(:set_vm)[:_return_fields], :placement_path,
                    'the update projection drops the non-wire knobs like the reload one'
    assert_equal PLACEMENT, server.placement_path,
                 'a local placement survives the update answer'
  end

  # --- the @old anchoring the WAN budget and the contract pin ------------------

  def test_a_loaded_save_costs_exactly_one_set_vm_and_no_get_vm
    service = RecordingServerService.new
    service.create_row = ROW.dup
    service.update_row = ROW.merge(notes: 'edited')
    server = loaded(service)
    server.notes = 'edited'
    server.save

    assert_equal %i[set_vm], service.verbs,
                 'the anchored @old answers dirty? and update without a dup.reload Get-VM round trip'
  end

  def test_a_save_leaves_the_model_clean
    service = RecordingServerService.new
    service.create_row = ROW.dup
    service.update_row = ROW.merge(notes: 'edited')
    server = loaded(service)
    server.notes = 'edited'
    server.save

    refute_predicate server, :dirty?, 'the save answer re-anchors @old, so the next dirty? sees no drift'
  end

  def test_a_reload_leaves_the_model_clean_and_still_saveable
    service = RecordingServerService.new
    service.create_row = ROW.dup
    service.update_row = ROW.merge(notes: 'edited again')
    server = loaded(service)
    server.notes = 'edited'
    server.reload

    refute_predicate server, :dirty?, 'reload re-anchors @old with the model dup, not the raw wire Hash'
    server.notes = 'edited again'
    server.save

    assert_equal 'edited again', service.args_for(:set_vm)[:notes]
    assert_equal 'HOST01.example.com', service.args_for(:set_vm)[:computer_name],
                 'old is a model after reload, so update can still read its identity'
  end

  def test_a_create_costs_no_get_vm_even_with_a_post_create_knob
    service = RecordingServerService.new
    service.create_row = ROW.dup
    service.update_row = ROW.merge(processor_count: 2)
    server = Fog::Hyperv::Compute::Server.new(service: service, name: 'testvm', processor_count: 2)
    server.create

    assert_equal %i[new_vm set_vm], service.verbs,
                 'New-VM already answered every attribute; the anchored @old replaces the dup.reload read'
  end

  def test_a_dynamic_memory_create_sends_the_callers_minimum_and_maximum
    service = RecordingServerService.new
    service.create_row = ROW.dup
    service.update_row = ROW.merge(dynamic_memory_enabled: true,
                                   memory_minimum: 1_073_741_824, memory_maximum: 8_589_934_592)
    server = Fog::Hyperv::Compute::Server.new(
      service: service, name: 'testvm', dynamic_memory_enabled: true,
      memory_minimum: 1_073_741_824, memory_maximum: 8_589_934_592
    )
    server.create

    changes = service.args_for(:set_vm)

    assert_equal 1_073_741_824, changes[:memory_minimum_bytes],
                 'the create stores the caller minimum under the model attribute name, not *_bytes'
    assert_equal 8_589_934_592, changes[:memory_maximum_bytes]
  end

  def test_a_dup_carries_its_own_associations_hash
    service = RecordingServerService.new
    service.create_row = ROW.dup
    server = loaded(service)
    server.associations[:security] = :cached
    copy = server.dup

    assert_equal :cached, copy.associations[:security], 'the snapshot sees what was cached'
    server.associations.delete(:security)

    assert_equal :cached, copy.associations[:security],
                 'and keeps it when the original evicts a memo — the snapshot shares no mutable state'
  end
end
