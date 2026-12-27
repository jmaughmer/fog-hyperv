# frozen_string_literal: true

require 'fog/hyperv/utils/winrm_execution'

module Fog
  module Hyperv
    module Utils
      # Adapts the transport to the execution collaborator.
      module WinrmShell
        SHELL_SETTINGS = WinrmExecution::SHELL_SETTINGS

        def close
          @winrm_execution.close
        end

        def reusable?
          @winrm_execution.reusable?
        end

        def with_reusable_shell(conn, retryable: true, &block)
          @winrm_execution.with_reusable_shell(conn, retryable: retryable, &block)
        end

        private

        def initialize_winrm_execution
          @winrm_execution = WinrmExecution.new(
            shell_opener: ->(conn) { open_reusable_shell(conn) },
            long_operation_closer: -> { close_long_operation_connections }
          )
        end

        def winrm_execution
          @winrm_execution
        end

        def shell_registry_mutex
          @winrm_execution.registry_mutex
        end

        def open_reusable_shell(conn)
          conn.shell(:powershell)
        end
      end
    end
  end
end
