# frozen_string_literal: true

module Fog::Attributes
  # Fog attribute type for handling arrays of enums from PowerShell,
  # where each value might be returned as a number or string depending on the context
  class Hypervenumarray < Default
    attr_reader :values

    def initialize(model, name, options)
      @values = options.fetch(:values, [])

      raise Fog::Hyperv::Errors::ServiceError, "#{values} is not a valid array or hash" \
        unless %w[Array Hash].include?(values.class.to_s)

      super
    end

    private

    # rubocop:disable Style/DocumentDynamicEvalDefinition -- Reporting false positive

    def ensure_value_getter
      return if model.private_method_defined?(:"#{name}_values")

      # The frozen map is allocated once at definition time and captured by
      # the closure: every read of <name>_values answers the same object
      # instead of allocating and freezing a fresh copy on every call.
      values = @values.freeze
      model.define_method(:"#{name}_values") { values }
      model.send(:private, :"#{name}_values")
    end

    def create_setter
      ensure_value_getter

      model.class_eval <<-SETTER, __FILE__, __LINE__ + 1
        # def <name>=: accepts one value or an array; nil entries are dropped,
        # numeric input indexes Array values or must be a Hash value (stored as
        # its key), anything else must name one of the enum's symbols.
        def #{name}=(new_values)
          new_values = [new_values].flatten unless new_values.is_a? Array
          attributes[:#{name}] = new_values.select(&:itself).map do |new_value|
            Fog::Attributes::HypervenumCast.cast(#{name}_values, new_value)
          end
        end
      SETTER
    end

    def create_getter
      ensure_value_getter

      model.class_eval <<-GETTER_NUM, __FILE__, __LINE__ + 1
        # def <name>_num: the numeric array — numbers pass through, symbols map
        # through the values (Hash lookup or Array index), nil answers nil.
        def #{name}_num
          _values = #{name}_values
          _value = attributes[:#{name}]

          return nil if _value.nil?
          _value.map do |v|
            if v.is_a?(Numeric)
              v
            else
              if _values.is_a?(Hash)
                _values.send(:[], v)
              else
                _values.index(v)
              end
            end
          end
        end
      GETTER_NUM

      super
    end
    # rubocop:enable Style/DocumentDynamicEvalDefinition
  end
end
