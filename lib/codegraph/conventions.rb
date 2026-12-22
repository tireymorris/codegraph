# frozen_string_literal: true

require_relative "rails/conventions"
require_relative "js/conventions"
require_relative "source/conventions"

module Codegraph
  # Rules for what each language's frameworks reach on their own, so that Query needs to know none of them.
  CONVENTIONS = [Rails::Conventions, JS::Conventions, Source::Conventions].freeze
end
