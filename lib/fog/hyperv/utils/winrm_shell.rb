# frozen_string_literal: true

require 'monitor'

module Fog
  module Hyperv
    module Utils
      # One reused PowerShell runspace per connection. A lost runspace is opened again once per
      # call. An answer lost after the script ran makes it run again, so requests that change
      # something pass retryable: false.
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
            (@shell_guard_states ||= {}.compare_by_identity).clear
          end
          close_long_operation_connections
          nil
        end

        # Whether the warm-session pool may reuse this client's shell: no
        # call in flight, no error escaped the last call unrecovered, and
        # not closed. The flag trio rides the call guard below.
        def reusable?
          in_flight = in_flight_mutex.synchronize { @in_flight_script_count.to_i.positive? }
          !in_flight && !@transport_error_seen && !@closed
        end

        private

        def with_reusable_shell(conn, retryable: true)
          # Identity-keyed: a recycled object_id must never hand a new connection an old shell.
          key = conn
          # Nested fog calls may re-enter the same connection guard.
          mutex = shell_registry_mutex.synchronize { (@shell_mutexes ||= {}.compare_by_identity)[key] ||= Monitor.new }
          state = shell_registry_mutex.synchronize do
            (@shell_guard_states ||= {}.compare_by_identity)[key] ||= { frames: [] }
          end
          mutex.synchronize do
            frame = { runs: 0, reopened: false, nested_activity: false, nested_error: false }
            state[:frames] << frame
            begin
              begin
                frame[:runs] = 0
                shell = cached_or_open_shell(key, conn)
                run = lambda do |script|
                  payload = shell_settings_applied?(key) ? script : "#{SHELL_SETTINGS}\n#{script}"
                  result = shell.run(payload)
                  shell_registry_mutex.synchronize { (@shell_settings_applied ||= {}.compare_by_identity)[key] = true }
                  frame[:runs] += 1
                  # An ancestor must not replay work performed by a nested call.
                  state[:frames][0...-1].each { |ancestor| ancestor[:nested_activity] = true }
                  result
                end
                result = with_in_flight_flag { yield run }
                @transport_error_seen = false
                result
              rescue StandardError => e
                state[:frames][0...-1].each { |ancestor| ancestor[:nested_error] = true }
                # A lost shell is EVICTED whether or not this call may retry — a
                # dead runspace never stays cached — and the retry only ever
                # repeats a call that returned nothing and had no nested activity.
                lost = shell_lost?(e)
                close_cached_shell_unlocked(key) if lost
                if retryable && frame[:runs].zero? && !frame[:reopened] && lost &&
                   !frame[:nested_activity] && !frame[:nested_error]
                  frame[:reopened] = true
                  retry
                end
                @transport_error_seen = true
                raise
              end
            ensure
              state[:frames].pop
              if state[:frames].empty?
                shell_registry_mutex.synchronize { (@shell_guard_states ||= {}.compare_by_identity).delete(key) }
              end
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

        # A counter keeps the client busy until the outermost nested guard exits.
        def with_in_flight_flag
          in_flight_mutex.synchronize { @in_flight_script_count = @in_flight_script_count.to_i + 1 }
          begin
            yield
          ensure
            in_flight_mutex.synchronize { @in_flight_script_count -= 1 }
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

        def in_flight_mutex
          @in_flight_mutex ||= Mutex.new
        end

        # Guards @shells and @shell_mutexes registries only — never held across network I/O.
        def shell_registry_mutex
          @shell_registry_mutex ||= Mutex.new
        end
      end
    end
  end
end
