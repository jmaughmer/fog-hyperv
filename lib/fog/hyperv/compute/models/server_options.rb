# frozen_string_literal: true

module Fog
  module Hyperv
    class Compute
      # Direct-mode VM auto-start/stop and nested-virtualization save helpers.
      module ServerOptions
        AUTO_START_ACTIONS = %w[Nothing StartIfRunning Start].freeze
        AUTO_STOP_ACTIONS = %w[TurnOff Save ShutDown].freeze

        private

        def append_vm_option_changes(changes)
          changes[:automatic_start_action] = automatic_start_action if valid_action_change?(:automatic_start_action, AUTO_START_ACTIONS)
          changes[:automatic_stop_action] = automatic_stop_action if valid_action_change?(:automatic_stop_action, AUTO_STOP_ACTIONS)
          return unless changed?(:expose_virtualization_extensions) && !expose_virtualization_extensions.nil?

          apply_expose_virtualization_extensions
        end

        def create_post_attributes
          post = {
            processor_count: processor_count > 1 ? processor_count : nil,
            notes: notes.nil? || notes == '' ? nil : notes
          }
          if dynamic_memory_enabled
            post.merge!(dynamic_memory_enabled: true, memory_minimum: memory_minimum,
                        memory_maximum: memory_maximum)
          end
          post.compact
        end

        def valid_action_change?(attribute, allowed)
          changed?(attribute) && allowed.include?(public_send(attribute))
        end

        def apply_expose_virtualization_extensions
          value = expose_virtualization_extensions ? '$true' : '$false'
          if service.respond_to?(:set_vm_processor)
            service.set_vm_processor(id: id, computer_name: computer_name,
                                     expose_virtualization_extensions: expose_virtualization_extensions)
          elsif service.respond_to?(:run_cmd)
            escaped_id = Fog::Hyperv::Utils::PsQuote.escape(id)
            service.run_cmd("$VM = Get-VM -Id '#{escaped_id}'; $null = $VM | Set-VMProcessor " \
                            "-ExposeVirtualizationExtensions #{value}",
                            _target_computer: computer_name, _skip_json: true, _retryable: false)
          end
        end
      end
    end
  end
end
