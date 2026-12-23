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
          shell_registry_mutex.synchronize { @closed = true }
          keys = shell_registry_mutex.synchronize { (@shells ||= {}.compare_by_identity).keys }
          keys.each do |key|
            mutex = shell_registry_mutex.synchronize { (@shell_mutexes ||= {}.compare_by_identity)[key] }
            if mutex
              mutex.synchronize { close_cached_shell_unlocked(key) }
            else
              close_cached_shell_unlocked(key)
            end
          end
          # Connection monitors stay registered: a waiter may already hold one.
          shell_registry_mutex.synchronize do
            (@shell_settings_applied ||= {}.compare_by_identity).clear
          end
          close_long_operation_connections
          nil
        end

        # Whether the warm-session pool may reuse this client's shell: no
        # call in flight, no error escaped the last call unrecovered, and
        # not closed. The flag trio rides the call guard below.
        def reusable?
          shell_registry_mutex.synchronize do
            !@in_flight_script_count.to_i.positive? && !@transport_error_seen && !@closed
          end
        end

        private

        def with_reusable_shell(conn, retryable: true, &block)
          # Identity-keyed: a recycled object_id must never hand a new connection an old shell.
          key = conn
          # Nested fog calls may re-enter the same connection guard.
          mutex = shell_registry_mutex.synchronize { (@shell_mutexes ||= {}.compare_by_identity)[key] ||= Monitor.new }
          mutex.synchronize do
            frame = enter_guard
            begin
              run_guarded_shell(key, conn, retryable: retryable, frame: frame) { |run| block.call(run) }
            ensure
              leave_guard(frame)
            end
          end
        end

        def run_guarded_shell(key, conn, retryable:, frame:)
          shell_registry_mutex.synchronize { frame[:runs] = 0 }
          shell = cached_or_open_shell(key, conn)
          run = lambda do |script|
            payload = shell_settings_applied?(key) ? script : "#{SHELL_SETTINGS}\n#{script}"
            result = shell.run(payload)
            shell_registry_mutex.synchronize do
              (@shell_settings_applied ||= {}.compare_by_identity)[key] = true
              frame[:runs] += 1
            end
            mark_guard_ancestors(frame, :nested_activity)
            result
          end
          result = yield run
          shell_registry_mutex.synchronize { @transport_error_seen = false }
          result
        rescue StandardError => e
          raise unless retry_guard?(key, e, retryable: retryable, frame: frame)

          retry
        end

        def enter_guard
          shell_registry_mutex.synchronize do
            thread_id = Thread.current.object_id
            parent = (@guard_frames || []).reverse.find { |candidate| candidate[:thread_id] == thread_id }
            frame = { thread_id: thread_id, parent: parent, runs: 0, reopened: false,
                      nested_activity: false, nested_error: false }
            (@guard_frames ||= []) << frame
            @in_flight_script_count = @in_flight_script_count.to_i + 1
            frame
          end
        end

        def leave_guard(frame)
          shell_registry_mutex.synchronize do
            @guard_frames.delete_if { |candidate| candidate.equal?(frame) }
            @in_flight_script_count -= 1
          end
        end

        def mark_guard_ancestors(frame, field)
          shell_registry_mutex.synchronize do
            ancestor = frame[:parent]
            while ancestor
              ancestor[field] = true
              ancestor = ancestor[:parent]
            end
          end
        end

        def retry_guard?(key, error, retryable:, frame:)
          mark_guard_ancestors(frame, :nested_error)
          lost = shell_lost?(error)
          close_cached_shell_unlocked(key) if lost
          allowed = shell_registry_mutex.synchronize do
            retryable && frame[:runs].zero? && !frame[:reopened] && lost &&
              !frame[:nested_activity] && !frame[:nested_error]
          end
          if allowed
            shell_registry_mutex.synchronize { frame[:reopened] = true }
          else
            shell_registry_mutex.synchronize { @transport_error_seen = true }
          end
          allowed
        end

        # The registry's cached shell, opened and registered when none is there.
        def cached_or_open_shell(key, conn)
          shell = shell_registry_mutex.synchronize { (@shells ||= {}.compare_by_identity)[key] }
          return shell if shell

          shell = open_reusable_shell(conn)
          shell_registry_mutex.synchronize { (@shells ||= {}.compare_by_identity)[key] = shell }
          shell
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
