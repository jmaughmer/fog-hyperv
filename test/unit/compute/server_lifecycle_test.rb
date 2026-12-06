# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/server'

# The Server lifecycle the WAN budget and the interface contract pin: what
# create/update project, what they answer, and what the model keeps. The fake
# answers EXACTLY the projected fields — the way Select-Object does on the
# wire — so a projection that drops a non-wire knob is a knob the answer
# cannot erase.
class UnitServerLifecycleTest < Minitest::Test
  class RecordingServerService
    attr_reader :calls
    attr_accessor :create_row, :update_row, :get_row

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
end
