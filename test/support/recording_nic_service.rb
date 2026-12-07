# frozen_string_literal: true

module TestSupport
  # Records what NetworkAdapter#update dispatches; each writer answers the shape
  # fog would merge back. The convert answers a synthetic adapter under a NEW id.
  class RecordingNicService
    attr_reader :calls
    attr_accessor :convert_row

    # The mode predicate every fog client answers; the double stands in for a
    # direct-mode client.
    def scvmm?
      false
    end

    def initialize
      @calls = []
      @convert_row = {
        id: 'NEW-1', name: 'Network Adapter', mac_address: '000000000000',
        is_legacy: false, dynamic_mac_address_enabled: true, switch_name: nil,
        management_os: false, vm_name: 'HOST01.example.com',
        # A real convert read-back answers the guards as the host carries them
        # (the compound copies, never the caller's queued intent), so the
        # re-anchored baseline leaves queued changes dirty for the set.
        mac_address_spoofing: 1, dhcp_guard: 1, router_guard: 1, allow_teaming: 1
      }
    end

    %i[convert set connect disconnect rename].each do |verb|
      define_method :"#{verb}_vm_network_adapter" do |**args|
        @calls << [verb, args]
        verb == :convert ? convert_row : {}
      end
    end

    def get_vm_network_adapter_vlan(**_args)
      {}
    end

    def set_vm_network_adapter_vlan(**args)
      @calls << [:set_vlan, args]
      {}
    end
  end
end
