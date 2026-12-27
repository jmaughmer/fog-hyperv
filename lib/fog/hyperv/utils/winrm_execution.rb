# frozen_string_literal: true

require 'monitor'

module Fog
  module Hyperv
    module Utils
      # Owns the state and synchronization of reusable PowerShell shells.
      class WinrmExecution
        SHELL_SETTINGS = [
          "$ConfirmPreference = 'None'",
          "$ErrorActionPreference = 'Stop'",
          '$PSNativeCommandUseErrorActionPreference = $true',
          "$ProgressPreference = 'SilentlyContinue'"
        ].join('; ').freeze

        def initialize(shell_opener: nil, long_operation_closer: nil)
          @shell_opener = shell_opener || ->(conn) { conn.shell(:powershell) }
          @long_operation_closer = long_operation_closer || -> {}
          @registry_mutex = Mutex.new
          @shells = {}.compare_by_identity
          @shell_mutexes = {}.compare_by_identity
          @shell_settings_applied = {}.compare_by_identity
          @guard_frames = []
          @in_flight_script_count = 0
          @transport_error_seen = false
          @closed = false
        end

        def close
          @registry_mutex.synchronize { @closed = true }
          keys = @registry_mutex.synchronize { @shells.keys }
          keys.each do |key|
            mutex = @registry_mutex.synchronize { @shell_mutexes[key] }
            if mutex
              mutex.synchronize { close_cached_shell_unlocked(key) }
            else
              close_cached_shell_unlocked(key)
            end
          end
          @registry_mutex.synchronize do
            @shell_settings_applied.clear
            @shell_mutexes.clear
          end
          @long_operation_closer.call
          nil
        end

        def reusable?
          @registry_mutex.synchronize do
            !@in_flight_script_count.positive? && !@transport_error_seen && !@closed
          end
        end

        def with_reusable_shell(conn, retryable: true, &block)
          mutex = @registry_mutex.synchronize { @shell_mutexes[conn] ||= Monitor.new }
          mutex.synchronize do
            frame = enter_guard
            begin
              run_guarded_shell(conn, retryable: retryable, frame: frame) { |run| block.call(run) }
            ensure
              leave_guard(frame)
            end
          end
        end

        private

        def run_guarded_shell(conn, retryable:, frame:)
          @registry_mutex.synchronize { frame[:runs] = 0 }
          shell = cached_or_open_shell(conn)
          run = lambda do |script|
            payload = shell_settings_applied?(conn) ? script : "#{SHELL_SETTINGS}\n#{script}"
            result = shell.run(payload)
            @registry_mutex.synchronize do
              @shell_settings_applied[conn] = true
              frame[:runs] += 1
            end
            mark_guard_ancestors(frame, :nested_activity)
            result
          end
          result = yield run
          @registry_mutex.synchronize { @transport_error_seen = false }
          result
        rescue StandardError => e
          raise unless retry_guard?(conn, e, retryable: retryable, frame: frame)

          retry
        end

        def enter_guard
          @registry_mutex.synchronize do
            thread_id = Thread.current.object_id
            parent = @guard_frames.reverse.find { |candidate| candidate[:thread_id] == thread_id }
            frame = { thread_id: thread_id, parent: parent, runs: 0, reopened: false,
                      nested_activity: false, nested_error: false }
            @guard_frames << frame
            @in_flight_script_count += 1
            frame
          end
        end

        def leave_guard(frame)
          @registry_mutex.synchronize do
            @guard_frames.delete_if { |candidate| candidate.equal?(frame) }
            @in_flight_script_count -= 1
          end
        end

        def mark_guard_ancestors(frame, field)
          @registry_mutex.synchronize do
            ancestor = frame[:parent]
            while ancestor
              ancestor[field] = true
              ancestor = ancestor[:parent]
            end
          end
        end

        def retry_guard?(conn, error, retryable:, frame:)
          lost = shell_lost?(error)
          close_cached_shell_unlocked(conn) if lost
          allowed = @registry_mutex.synchronize do
            retryable && frame[:runs].zero? && !frame[:reopened] && lost &&
              !frame[:nested_activity] && !frame[:nested_error]
          end
          if allowed
            @registry_mutex.synchronize { frame[:reopened] = true }
          else
            # Only an error that escapes without recovering poisons the outer
            # frames: a transient error the retry absorbed is invisible to them.
            mark_guard_ancestors(frame, :nested_error)
            @registry_mutex.synchronize { @transport_error_seen = true }
          end
          allowed
        end

        def cached_or_open_shell(conn)
          shell = @registry_mutex.synchronize { @shells[conn] }
          return shell if shell

          shell = @shell_opener.call(conn)
          @registry_mutex.synchronize { @shells[conn] = shell }
          shell
        end

        def shell_settings_applied?(conn)
          @registry_mutex.synchronize { @shell_settings_applied[conn] ? true : false }
        end

        def shell_lost?(error)
          return true if error.is_a?(Errno::ECONNRESET)

          klass = error.class.name.to_s
          return true if klass.end_with?('WinRMHTTPTransportError')
          return false unless klass.end_with?('WinRMWSManFault')

          code = error.respond_to?(:code) ? error.code.to_s : ''
          code == '2150858843' || error.message.to_s.include?('2150858843')
        end

        def close_cached_shell_unlocked(key)
          shell = @registry_mutex.synchronize do
            cached = @shells.delete(key)
            @shell_settings_applied.delete(key)
            cached
          end
          return unless shell

          shell.close
        rescue StandardError => e
          Fog::Logger.debug "closing a cached PowerShell shell failed: #{e.message}"
        end
      end
    end
  end
end
