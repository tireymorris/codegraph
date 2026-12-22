# frozen_string_literal: true

require "active_support/core_ext/string/inflections"
require_relative "../lineage"

module Codegraph
  module Rails
    # What Rails and common gems reach without any code naming it.
    class Conventions
      include Lineage

      LANGUAGES = [:ruby, :erb, :sql, :yaml, nil].freeze
      # Keys Rails and common gems look up by convention rather than through a `t` call.
      I18N = /\A(activerecord|activemodel|errors|date|time|datetime|number|helpers|support|i18n|devise|views\.pagination|[a-z_]+_mailer\.[a-z_]+\.subject)(\.|\z)/
      PUBLIC_API_OWNERS = %w[Controller Mailer Job Worker Tool Serializer Channel Preview].freeze
      # Methods Rails and Devise call by name on app classes.
      METHODS = %w[
        table_name_prefix to_param to_partial_path to_key cache_key user_for_paper_trail default_url_options
        search_data should_index? flipper_id
        after_sign_in_path_for after_sign_out_path_for after_sign_up_path_for after_inactive_sign_up_path_for
      ].freeze
      RUBY_METHODS = %w[
        initialize perform call method_missing respond_to_missing? to_s as_json inspect
        inherited included extended prepended method_added singleton_method_added const_missing
      ].freeze
      # Columns that Rails, an association or an attachment fills in without naming them.
      MANAGED_COLUMN = /\A(id|type|created_at|updated_at|lock_version|\w+_(id|count|file_name|file_size|content_type))\z/
      # Classes the framework finds by naming convention or directory scan, never by constant reference.
      DISCOVERED_ANCESTORS = %w[
        ActionMailbox::Base ActionMailer::Preview ActionCable::Connection::Base ActionCable::Channel::Base Administrate::BaseDashboard
        Rails::Generators::Base Rails::Generators::NamedBase
      ].freeze
      # Overrides of templates that gems render.
      GEM_VIEW_DIRS = %w[devise/ doorkeeper/ kaminari/ exception_notifier/ fields/ admin/application/ active_storage/ layouts/action_text/ layouts/turbo_rails/].freeze
      MEMBERS = {
        "ActionCable::Connection::Base" => %w[connect disconnect],
        "Administrate::BaseDashboard" => %w[ATTRIBUTE_TYPES COLLECTION_ATTRIBUTES SHOW_PAGE_ATTRIBUTES FORM_ATTRIBUTES COLLECTION_FILTERS display_resource],
        "ActiveModel::EachValidator" => %w[validate_each check_validity!],
        "ActiveModel::Validator" => %w[validate]
      }.freeze
      # Methods a library's tree walker calls by the kind of node it meets.
      HOOKS = { /(\A|::)Visitor\z/ => /\Avisit_/, /\ARuboCop::Cop::(Base|Cop)\z/ => /\A(on|after)_/, /\AParser::AST::Processor\z/ => /\Aon_/ }.freeze

      def initialize(graph)
        @graph = graph
      end

      def languages = LANGUAGES

      def entry_point?(node)
        name = node[:name].to_s
        return true if RUBY_METHODS.include?(name)

        case node[:kind]
        when :method then public_api?(node) || METHODS.include?(name) || member?(node[:props][:owner], name) || hook?(node[:props][:owner], name)
        when :constant then member?(*name.rpartition("::").values_at(0, 2))
        when :class then ancestor_names(node).intersect?(DISCOVERED_ANCESTORS) || enumerated?(node) || constantized?(node)
        when :module then namespace?(node) || name.end_with?("::ClassMethods")
        when :table then name.match?(/\A(active_storage|action_text|action_mailbox)_/)
        when :view then name.start_with?(*GEM_VIEW_DIRS)
        when :i18n_key then translated_by_convention?(node)
        when :column then managed_column?(node)
        end
      end

      # The route's action has a method somewhere up its controller's hierarchy, or a template Rails renders on its own.
      def routed?(edge)
        controller, action = bare(edge[:to]).split("#", 2)
        node = @graph.node("rb:#{controller}")
        return true unless node && node[:locations].any?
        return true if superclass_chain(node[:id]).drop(1).any? { !@graph.node(it)&.dig(:locations)&.any? && !it.start_with?("rb:ActionController::") }
        return true if ancestors(node[:id]).any? { @graph.node("#{it}##{action}")&.dig(:locations)&.any? }

        templates.include?("#{controller.delete_suffix('Controller').underscore}/#{action}")
      end

      private
      def public_api?(node) = node[:props][:visibility] == :public && node[:props][:owner].to_s.end_with?(*PUBLIC_API_OWNERS)

      def templates
        @templates ||= @graph.nodes.each_key.filter_map { it.delete_prefix("view:app/views/").sub(/\..*\z/, "") if it.start_with?("view:app/views/") }.to_set
      end

      def member?(owner, name)
        klass = @graph.node("rb:#{owner}")
        klass && MEMBERS.any? { |ancestor, members| members.include?(name) && ancestor_names(klass).include?(ancestor) }
      end

      def hook?(owner, name)
        parents = HOOKS.filter_map { |parent, method| parent if name.match?(method) }
        parents.any? && (klass = @graph.node("rb:#{owner}")) && ancestor_names(klass).any? { |ancestor| parents.any? { ancestor.match?(it) } }
      end

      # `Base.descendants` reaches every subclass.
      def enumerated?(node) = ancestor_names(node).any? { @graph.node("rb:#{it}")&.dig(:props, :enumerated) }

      # `"Rules::#{name}".constantize` reaches the classes directly under Rules.
      def constantized?(node)
        @class_patterns ||= @graph.nodes.each_value.flat_map { Array(it[:props][:class_patterns]) }.uniq.map { /\A#{Regexp.escape(it).gsub('\*', '\w+')}\z/ }
        @class_patterns.any? { node[:name].to_s.match?(it) }
      end

      def managed_column?(node)
        name = node[:name].to_s.split(".").last
        return true if name.match?(MANAGED_COLUMN) || @graph.in_edges(node[:id], type: :maps_to_column).empty?

        { "type" => "id", "updated_at" => "file_name", "processing" => "file_name" }.any? do |suffix, sibling|
          name.end_with?("_#{suffix}") && @graph.node?("#{node[:id].delete_suffix(suffix)}#{sibling}")
        end
      end

      def translated_by_convention?(node)
        return true if node[:props][:subtree] || node[:props][:dynamic] || node[:props][:gem] || node[:name].match?(I18N)

        segments = node[:name].split(".")
        return true if (1...segments.size).any? { @graph.in_edges("i18n:#{segments.first(it).join('.')}", type: :translates).any? }

        @i18n_patterns ||= @graph.nodes.each_value.filter_map do |other|
          next unless other[:kind] == :i18n_key && other[:props][:dynamic] && other[:name].split(".").any? { it.match?(/\A[\w-]+\z/) }

          /\A#{Regexp.escape(other[:name]).gsub('\*', '[^.]*')}(\.|\z)/
        end
        @i18n_patterns.any? { node[:name].match?(it) }
      end
    end
  end
end
