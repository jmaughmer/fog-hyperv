# frozen_string_literal: true

module Fog
  module Hyperv
    module Utils
      # One PowerShell runspace per connection, reused across calls: the
      # shell registry, the settings-on-open rule, and the lost-shell reopen.
      # A lost runspace reopens once per call — but `runs` counts RETURNED
      # round trips, and the whole joined script is ONE round trip, so a
      # response lost after the host ran the script re-runs it end to end.
      # Only idempotent calls are safe to repeat blindly; mutating requests
      # pass retryable: false.
      module WinrmShell
        # No confirmations, stop on error, no progress rendering (a rendered progress bar
        # puts control characters in the reply and breaks parsing).
        SHELL_SETTINGS = [
          "$ConfirmPreference = 'None'",
          "$ErrorActionPreference = 'Stop'",
          '$PSNativeCommandUseErrorActionPreference = $true',
          "$ProgressPreference = 'SilentlyContinue'"
        ].join('; ').freeze

        def close
          keys = shell_registry_mutex.synchronize { (@shells ||= {}).keys }
          keys.each do |key|
            mutex = shell_registry_mutex.synchronize { (@shell_mutexes ||= {})[key] }
            if mutex
              mutex.synchronize { close_cached_shell_unlocked(key) }
            else
              close_cached_shell_unlocked(key)
            end
          end
          nil
        end

        private

        def with_reusable_shell(conn, retryable: true)
          key = conn.object_id
          mutex = shell_registry_mutex.synchronize { (@shell_mutexes ||= {})[key] ||= Mutex.new }
          mutex.synchronize do
            reopened = false
            begin
              runs = 0
              shell = shell_registry_mutex.synchronize { (@shells ||= {})[key] }
              unless shell
                shell = open_reusable_shell(conn)
                shell_registry_mutex.synchronize { (@shells ||= {})[key] = shell }
              end
              run = lambda do |script|
                payload = shell_settings_applied?(key) ? script : "#{SHELL_SETTINGS}\n#{script}"
                result = shell.run(payload)
                shell_registry_mutex.synchronize { (@shell_settings_applied ||= {})[key] = true }
                runs += 1
                result
              end
              yield run
            rescue StandardError => e
              raise unless retryable && runs.zero? && !reopened && shell_lost?(e)

              reopened = true
              close_cached_shell_unlocked(key)
              retry
            end
          end
        end

        def shell_settings_applied?(key)
          shell_registry_mutex.synchronize { (@shell_settings_applied ||= {})[key] ? true : false }
        end

        # A fresh runspace; settings ride the first script sent through it.
        def open_reusable_shell(conn)
          conn.shell(:powershell)
        end

        # Whether the machine said THIS shell is gone (WS-Man fault, transport error, or reset).
        def shell_lost?(error)
          return true if error.is_a?(Errno::ECONNRESET)

          klass = error.class.name.to_s
          return true if klass.end_with?('WinRMHTTPTransportError')
          return false unless klass.end_with?('WinRMWSManFault')

          code = error.respond_to?(:code) ? error.code.to_s : ''
          code == '2150858843' || error.message.to_s.include?('2150858843')
        end

        # Release one connection's cached runspace (caller already holds the key's mutex).
        def close_cached_shell_unlocked(key)
          shell = shell_registry_mutex.synchronize do
            s = (@shells ||= {}).delete(key)
            (@shell_settings_applied ||= {}).delete(key)
            s
          end
          return unless shell

          shell.close
        rescue StandardError => e
          Fog::Logger.debug "closing a cached PowerShell shell failed: #{e.message}"
        end

        # Guards @shells and @shell_mutexes registries only — never held across network I/O.
        def shell_registry_mutex
          @shell_registry_mutex ||= Mutex.new
        end
      end
    end
  end
end
