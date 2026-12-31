# frozen_string_literal: true

module Fog
  module Hyperv
    module Utils
      # The escape a PowerShell single-quoted literal needs: double the five characters
      # that end one; backslashes pass through untouched (they are not special there).
      module PsQuote
        QUOTE_CHARS = ["'", "\u2018", "\u2019", "\u201A", "\u201B"].freeze

        QUOTE_PATTERN = Regexp.union(QUOTE_CHARS).freeze

        class << self
          # The value with every literal-ending character doubled; a non-string is refused.
          def escape(value)
            unless value.is_a?(String)
              raise ArgumentError,
                    "PsQuote.escape embeds one string and got #{value.class}; " \
                    'a value that is not text has no single-quoted rendering'
            end

            value.gsub(QUOTE_PATTERN) { |quote| quote * 2 }
          end

          # A path for a -Path parameter that knows wildcards. PowerShell escapes with a backtick.
          def literal_path(value)
            value.to_s.gsub(/[\[\]*?`]/) { |character| "`#{character}" }
          end

          # The value AS a single-quoted literal: the escape, wrapped.
          def quote(value)
            "'#{escape(value)}'"
          end
        end
      end
    end
  end
end
