# frozen_string_literal: true

module Fog::Attributes
  # Fog attribute type for handling enums from PowerShell,
  # where the value might be a number or string depending on the context
  class Hypervenum < Default
    attr_reader :values

    def initialize(model, name, options)
      @values = options.fetch(:values)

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
        # def <name>=: numeric input indexes Array values or must be a Hash
        # value (stored as its key); nil clears; anything else must name one
        # of the enum's symbols and is stored as the symbol.
        def #{name}=(new_value)
          attributes[:#{name}] =
            new_value.nil? ? nil : Fog::Attributes::HypervenumCast.cast(#{name}_values, new_value)
        end
      SETTER
    end

    def create_getter
      ensure_value_getter

      model.class_eval <<-GETTER_NUM, __FILE__, __LINE__ + 1
        # def <name>_num: the numeric value — a number passes through, a symbol
        # maps through the values (Hash lookup or Array index), nil answers nil.
        def #{name}_num
          _values = #{name}_values
          _value = attributes[:#{name}]

          return nil if _value.nil?
          if _value.is_a?(Numeric)
            _value
          else
            if _values.is_a?(Hash)
              _values.send(:[], _value)
            else
              _values.index(_value)
            end
          end
        end
      GETTER_NUM

      super
    end
    # rubocop:enable Style/DocumentDynamicEvalDefinition
  end
end
