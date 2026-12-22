# frozen_string_literal: true

require_relative "frameworks/registered_routes"
require_relative "frameworks/annotated_routes"
require_relative "frameworks/django_routes"
require_relative "frameworks/file_routes"
require_relative "frameworks/models"
require_relative "frameworks/nested_routes"
require_relative "frameworks/messages"
require_relative "frameworks/templates"

module Codegraph
  module Source
    # In order: templates look up routes by name, so they come last.
    FRAMEWORKS = [Frameworks::RegisteredRoutes, Frameworks::AnnotatedRoutes, Frameworks::DjangoRoutes, Frameworks::FileRoutes, Frameworks::NestedRoutes,
                  Frameworks::Models, Frameworks::Messages, Frameworks::Templates].freeze
  end
end
