# frozen_string_literal: true

module Fog
  module Hyperv
    class Compute
      # The VM show page's batched display read, kept out of Server's body:
      # one service call fills the associations the page renders, and it
      # fails open — a page must never die on a display read.
      module ServerDisplay
        DISPLAY_ASSOCIATIONS = %i[bios security network_adapters hard_drives dvd_drives].freeze

        # Load the batched display read into the VM show page's associations; fails open.
        # @return [Boolean] whether the batch answered and was loaded
        def load_display_summary!
          return scvmm_load_display_summary! if service.scvmm?
          return false unless persisted?

          fetch = lambda do
            service.get_vm_display_summary(vm_id: vm_id, computer_name: computer_name, bios: generation == :BIOS)
          rescue StandardError
            nil
          end

          hydrate_display_summary!(fetch: fetch) do |reply|
            load_display_firmware(reply[:firmware])
            self.network_adapters = Array(reply[:network_adapters]) if reply[:network_adapters]
            self.hard_drives = Array(reply[:hard_drives]) if reply[:hard_drives]
            load_display_vhds(reply[:vhds])
            load_display_vlans(reply[:vlans])
            load_display_security(reply[:security])
            self.checkpoint_count = reply[:checkpoint_count]
          end
        end

        private

        def hydrate_display_summary!(fetch:)
          return true if display_summary_loaded?

          reply = fetch.call
          return false if reply.nil?

          begin
            yield reply
          rescue StandardError
            reset_display_summary!
            return false
          end
          @display_summary = reply
          @display_summary_loaded = true
          true
        end

        def display_summary_loaded?
          @display_summary_loaded == true
        end

        def reset_display_summary!
          DISPLAY_ASSOCIATIONS.each { |name| associations.delete(name) }
          self.checkpoint_count = nil
          remove_instance_variable(:@display_summary) if instance_variable_defined?(:@display_summary)
          remove_instance_variable(:@display_summary_loaded) if instance_variable_defined?(:@display_summary_loaded)
        end

        # Pin each VLAN row to the adapter whose read produced it — the batch
        # pairs them at construction; a row without its adapter's id stays lazy.
        def load_display_vlans(rows)
          by_id = network_adapters.to_h { |nic| [nic.id.to_s.downcase, nic] }
          Array(rows).each do |row|
            adapter_id = row[:adapter_id]
            next if adapter_id.nil? || adapter_id.to_s.empty?

            nic = by_id[adapter_id.to_s.downcase]
            next unless nic

            nic.vlan_setting = Fog::Hyperv::Compute::NetworkAdapterVlan.new(
              **row.except(:adapter_id), parent_adapter: nic, service: @service, vm: self
            )
          end
        end

        # The security row hydrates the memo the lazy getter reads; a Gen 1
        # machine (or an absent Get-VMSecurity) leaves it nil and lazy.
        def load_display_security(row)
          return if row.nil? || row.empty?
          return if associations[:security]

          associations[:security] = Fog::Hyperv::Compute::Security.new(
            **row, vm: self, service: @service, computer: @computer, cluster: @cluster
          )
        end

        # The first firmware row of the machine's own generation; a nil section stays lazy.
        def load_display_firmware(rows)
          rows = [rows].flatten.compact
          return if rows.empty? || associations[:bios]

          klass = generation == :BIOS ? Fog::Hyperv::Compute::Bios : Fog::Hyperv::Compute::Firmware
          associations[:bios] = klass.new(**rows.first, vm: self, service: service, computer: @computer, cluster: @cluster)
        end

        # Pin each VHD row to the drive whose path the host opened it as; others stay lazy.
        def load_display_vhds(rows)
          by_path = {}
          Array(rows).each { |row| by_path[row[:path].to_s.downcase] = row if row[:path] }
          return if by_path.empty?

          hard_drives.each do |hdd|
            row = by_path[hdd.path.to_s.downcase]
            next unless row

            hdd.vhd = Fog::Hyperv::Compute::Vhd.new(**row, service: service, computer_name: computer_name)
          end
        end
      end
    end
  end
end
