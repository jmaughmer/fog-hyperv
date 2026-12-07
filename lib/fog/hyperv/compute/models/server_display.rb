# frozen_string_literal: true

module Fog
  module Hyperv
    class Compute
      # The VM show page's batched display read, kept out of Server's body:
      # one service call fills the associations the page renders, and it
      # fails open — a page must never die on a display read.
      module ServerDisplay
        # Load the batched display read into the VM show page's associations; fails open.
        # @return [Boolean] whether the batch answered and was loaded
        def load_display_summary!
          return false unless persisted?

          return scvmm_load_display_summary! if service.scvmm?

          reply = begin
            service.get_vm_display_summary(vm_id: vm_id, computer_name: computer_name, bios: generation == :BIOS)
          rescue StandardError
            nil
          end
          return false if reply.nil?

          load_display_firmware(reply[:firmware])
          self.network_adapters = Array(reply[:network_adapters]) if reply[:network_adapters]
          self.hard_drives = Array(reply[:hard_drives]) if reply[:hard_drives]
          load_display_vhds(reply[:vhds])
          true
        end

        private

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
