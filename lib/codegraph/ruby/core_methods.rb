# frozen_string_literal: true

require "active_support/all"
require "active_record"

module Codegraph
  module Ruby
    # Method names that exist on core/ActiveSupport/ActiveRecord objects, so a repo method sharing one
    # can't be bound by name alone.
    module CoreMethods
      CLASSES = [
        Object, String, Array, Hash, Integer, Float, Symbol, NilClass, Time, Date, DateTime, Range, Regexp, Set,
        Struct, Exception, Proc, IO, File, BigDecimal, ActiveSupport::TimeWithZone, ActiveSupport::Duration,
        ActiveRecord::Base, ActiveRecord::Relation, ActiveModel::Errors
      ].freeze

      NAMES = CLASSES.flat_map { it.instance_methods.map(&:to_s) + it.methods.map(&:to_s) }
        .concat(Enumerable.instance_methods.map(&:to_s), Kernel.private_instance_methods.map(&:to_s))
        .to_set.freeze

      def self.include?(name) = NAMES.include?(name)

      def self.exclude?(name) = !include?(name)
    end
  end
end
