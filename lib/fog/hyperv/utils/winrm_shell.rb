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
          @closed = true
          keys = shell_registry_mutex.synchronize { (@shells ||= {}.compare_by_identity).keys }
          keys.each do |key|
            mutex = shell_registry_mutex.synchronize { (@shell_mutexes ||= {}.compare_by_identity)[key] }
            if mutex
              mutex.synchronize { close_cached_shell_unlocked(key) }
            else
              close_cached_shell_unlocked(key)
            end
          end
          shell_registry_mutex.synchronize do
            (@shell_mutexes ||= {}.compare_by_identity).clear
            (@shell_settings_applied ||= {}.compare_by_identity).clear
          end
          close_long_operation_connections
          nil
        end

        # Whether the warm-session pool may reuse this client's shell: no
        # call in flight, no error escaped the last call unrecovered, and
        # not closed. The flag trio rides the call guard below.
        def reusable?
          !@in_flight_script && !@transport_error_seen && !@closed
        end

        private

        def with_reusable_shell(conn, retryable: true)
          # Identity-keyed: a recycled object_id must never hand a new connection an old shell.
          key = conn
          mutex = shell_registry_mutex.synchronize { (@shell_mutexes ||= {}.compare_by_identity)[key] ||= Mutex.new }
          mutex.synchronize do
            reopened = false
            begin
              runs = 0
              shell = cached_or_open_shell(key, conn)
              run = lambda do |script|
                payload = shell_settings_applied?(key) ? script : "#{SHELL_SETTINGS}\n#{script}"
                result = shell.run(payload)
                shell_registry_mutex.synchronize { (@shell_settings_applied ||= {}.compare_by_identity)[key] = true }
                runs += 1
                result
              end
              result = with_in_flight_flag { yield run }
              @transport_error_seen = false
              result
            rescue StandardError => e
              # A lost shell is EVICTED whether or not this call may retry — a
              # dead runspace never stays cached — and the retry only ever
              # repeats a call that returned nothing.
              lost = shell_lost?(e)
              close_cached_shell_unlocked(key) if lost
              if retryable && runs.zero? && !reopened && lost
                reopened = true
                retry
              end
              @transport_error_seen = true
              raise
            end
          end
        end

        # The registry's cached shell, opened and registered when none is there.
        def cached_or_open_shell(key, conn)
          shell = shell_registry_mutex.synchronize { (@shells ||= {}.compare_by_identity)[key] }
          return shell if shell

          shell = open_reusable_shell(conn)
          shell_registry_mutex.synchronize { (@shells ||= {}.compare_by_identity)[key] = shell }
          shell
        end

        # A call in flight is never idle, and the flag clears even when the
        # call's error escapes: tainting is the rescue leg's work, not this.
        def with_in_flight_flag
          @in_flight_script = true
          begin
            yield
          ensure
            @in_flight_script = false
          end
        end

        def shell_settings_applied?(key)
          shell_registry_mutex.synchronize { (@shell_settings_applied ||= {}.compare_by_identity)[key] ? true : false }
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
