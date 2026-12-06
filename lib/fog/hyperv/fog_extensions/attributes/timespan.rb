# frozen_string_literal: true

module Fog::Attributes
  # Fog attribute type for handling TimeSpan values from PowerShell
  class Hypervtimespan < Fog::Attributes::Default
    private

    # rubocop:disable Style/DocumentDynamicEvalDefinition

    def create_setter
      # Possible input values are;
      # 00:00:00 - string-converted TimeSpan (hh:mm:ss)
      # 1.02:03:04 - string-converted TimeSpan over a day (d.hh:mm:ss)
      # {hours: 0, minutes: 0... total_seconds: 0} - hash containing the TimeSpan data
      # 3661.5 - Numeric, already in seconds
      model.class_eval <<-SETTER, __FILE__, __LINE__ + 1
        def #{name}=(new_#{name})
          if new_#{name}.nil?
            attributes[:#{name}] = nil
          elsif new_#{name}.is_a?(Numeric)
            attributes[:#{name}] = new_#{name}.to_f
          elsif new_#{name}.is_a?(Hash)
            attributes[:#{name}] = new_#{name}[:total_seconds]
          elsif (m = /\\A(?<sign>-)?(?:(?<d>\\d+)\\.)?(?<h>\\d+):(?<min>\\d+):(?<s>\\d+(?:\\.\\d+)?)\\z/.match(new_#{name}.to_s.strip))
            total = m[:d].to_i * 86_400 + m[:h].to_i * 3600 + m[:min].to_i * 60 + m[:s].to_f
            attributes[:#{name}] = m[:sign] ? -total : total
          end
        end
      SETTER
    end
    # rubocop:enable Style/DocumentDynamicEvalDefinition
  end
end
