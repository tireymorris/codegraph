require_relative "../support/source_tree"

RSpec.describe Codegraph::Ruby::RailsDsl do
  subject { graph.nodes.each_value.select { it[:kind] == :method && it[:props][:generated_by] }.pluck(:id).map { it.delete_prefix("rb:Order") } }

  let(:graph) { build_graph("config/application.rb" => "", "app/models/order.rb" => "class Order < ActiveRecord::Base\n#{body}\nend\n") }

  {
    "an enum written as a list" => ["enum :state, %i[open]", %w[.states #open? #open! .open .not_open]],
    "an enum written as a hash" => ["enum :state, { open: 0 }", %w[.states #open? #open! .open .not_open]],
    "an enum in the older style" => ["enum state: { open: 0 }, _prefix: true, _suffix: :now", %w[.states #state_open_now? #state_open_now! .state_open_now .not_state_open_now]],
    "an enum with a prefix and a suffix" => ["enum :state, %i[open], prefix: :is, suffix: true", %w[.states #is_open_state? #is_open_state! .is_open_state .not_is_open_state]],
    "an enum without scopes" => ["enum :state, { open: 0 }, scopes: false", %w[.states #open? #open!]],
    "a class attribute" => ["class_attribute :limit", %w[.limit .limit= .limit? #limit #limit= #limit?]],
    "a class attribute kept off instances" => ["class_attribute :limit, instance_accessor: false, instance_predicate: false", %w[.limit .limit=]],
    "a module reader" => ["mattr_reader :limit", %w[.limit #limit]],
    "a store" => ["store_accessor :settings, :color", %w[#color #color=]],
    "delegates with a prefix" => ["delegate :name, to: :user, prefix: :buyer", %w[#buyer_name]],
    "Forwardable delegators" => ["def_delegators :@items, :size, :each\ndef_delegator :@items, :first", %w[#size #each #first]],
    "one attachment" => ["has_one_attached :receipt", %w[#receipt #receipt= #receipt_attachment #receipt_blob]],
    "a secure token" => ["has_secure_token\nhas_secure_token :key", %w[#regenerate_token #regenerate_key]],
    "a password" => ["has_secure_password", %w[#authenticate #password #password=]],
    "nested attributes" => ["accepts_nested_attributes_for :items", %w[#items_attributes=]],
    "an alias" => ["alias_attribute :label, :title", %w[#label]]
  }.each do |macro, (source, methods)|
    context "with #{macro}" do
      let(:body) { source }

      it { is_expected.to match_array methods }
    end
  end
end
