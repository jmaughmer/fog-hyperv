# frozen_string_literal: true

class Fog::Hyperv::Compute
  # The SCVMM management mode's model dispatch: every branch answers when the
  # service is an SCVMM client, and the direct path stays byte-identical —
  # these are the contract's requests, not WMI. teardown and #create stay
  # direct: the plugin's lifecycle owns the SCVMM create and destroy flows
  # (checkpoint guard, pool release, route and ride cleanup). Every
  # VM-targeted verb forwards the model's own scvmm_id as its lookup hint.
  module ServerScvmm
    private

    # The direct-mode associations read the host's own cmdlets; in SCVMM mode
    # the VMM server answers the machine — a refusal, never a doomed dial.
    def refuse_scvmm_mode!(association)
      return unless service.scvmm?

      raise Fog::Hyperv::Errors::OperationRefused,
            "#{association} is a direct-mode read; in SCVMM mode the machine is configured through the VMM server"
    end

    public

    def scvmm_start
      service.start_scvmm_vm(id: id, scvmm_id: scvmm_id)
      true
    end

    def scvmm_stop(turn_off:)
      service.stop_scvmm_vm(id: id, turn_off: turn_off, scvmm_id: scvmm_id)
      # Keep state fresh so a following #destroy does not stop it twice.
      self.state = :Off
      true
    end

    def scvmm_restart
      service.restart_scvmm_vm(id: id, scvmm_id: scvmm_id)
      true
    end

    def scvmm_destroy
      service.remove_scvmm_vm(id: id, scvmm_id: scvmm_id)
      true
    end

    # The SCVMM-mode reload: the D3 row (id, scvmm_id, computer_name, state,
    # memory in bytes, processor_count, generation, ...) merged over the
    # model — the same identity rule the request answers.
    def scvmm_reload
      merge_attributes(service.get_scvmm_vm(id: id, scvmm_id: scvmm_id))
      @scvmm_summary_loaded = false
      self
    end

    # The compound show read fills the page's collections and merges the
    # machine's own row first, so every attribute comes from ONE answer; it
    # fails open exactly like the direct display read — a page must never die
    # on a display read.
    def scvmm_load_display_summary!
      # The unplaced window resolves through the SCVMM ID — the stored
      # machine's VMId is null until placement.
      wire_id = id.to_s.strip.empty? ? scvmm_id : id
      return false if wire_id.to_s.strip.empty?
      return true if @scvmm_summary_loaded

      reply = begin
        service.get_scvmm_vm_display_summary(id: wire_id, scvmm_id: scvmm_id)
      rescue StandardError => e
        logger.debug "the SCVMM display summary read failed open: #{e.class}: #{e.message}"
        nil
      end
      return false if reply.nil?

      @scvmm_summary = reply
      @scvmm_summary_loaded = true
      merge_attributes(reply[:vm]) if reply[:vm]
      self.network_adapters = stamped_adapter_rows(reply[:network_adapters]) if reply[:network_adapters]
      self.hard_drives = Fog::Hyperv.wrap_rows(reply[:hard_drives]) if reply[:hard_drives]
      self.dvd_drives = Fog::Hyperv.wrap_rows(reply[:dvd_drives]) if reply[:dvd_drives]
      # The count the compound show already answered — surfaced so the show
      # page's checkpoint card gates its lazy list on it (nil stays nil: the
      # page serves the lazy read, never a guessed zero).
      self.checkpoint_count = reply[:checkpoints_count]
      true
    end

    # The lazy collection read: ONE display-summary read per model state —
    # the first access hydrates, the rest ride the answer; a failed read
    # answers the empty section (fail open), and the reload resets the memo.
    def scvmm_summary_rows(section)
      scvmm_load_display_summary! unless @scvmm_summary_loaded

      @scvmm_summary_loaded ? Fog::Hyperv.wrap_rows(@scvmm_summary[section]) : []
    end

    # The unplaced stored-VM window: the wire's VMId is null until placement,
    # and the adapter's edit path resolves the machine through vm_id — stamp
    # the machine's resolving identity onto every hydrated row whose live VMId
    # is null, so an adapter read in that window can still be edited.
    def stamped_adapter_rows(rows)
      stamp = scvmm_id.to_s.strip.empty? ? id : scvmm_id
      Fog::Hyperv.wrap_rows(rows).map do |row|
        row[:vm_id] = stamp if row.is_a?(Hash) && row[:vm_id].to_s.strip.empty?
        row
      end
    end
  end
end
