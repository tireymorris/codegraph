require_relative "../support/source_tree"

RSpec.describe "What Rails finds by name" do
  let(:graph) { build_graph("config/application.rb" => "", **sources) }

  describe "translations" do
    subject { targets("rb:OrdersController#show", :translates) }

    let(:sources) do
      {
        "config/locales/en.yml" => "en:\n  orders:\n    show:\n      title: Order\n    paid: Paid\n    states:\n      open: Open\n  stale: Old\n",
        "app/controllers/orders_controller.rb" => <<~RUBY
          class OrdersController < ActionController::Base
            def show = #{expression}
            def label(key) = t("orders.\#{key}")
            def scoped(key) = t(key, scope: :orders)
          end
        RUBY
      }
    end

    {
      "a key relative to the action" => ["t('.title')", %w[i18n:orders.show.title]],
      "a scope" => ["I18n.t(:open, scope: [:orders, :states])", %w[i18n:orders.states.open]],
      "a scope known at runtime" => ["t(:open, scope: [:orders, params[:kind]])", %w[i18n:orders.*.open]],
      "an interpolated key" => ["t(\"orders.states.\#{params[:state]}\")", %w[i18n:orders.states.*]],
      "either of two keys" => ["t(params[:a] ? 'orders.paid' : 'stale')", %w[i18n:orders.paid i18n:stale]],
      "a helper that adds a prefix" => ["label('paid')", %w[i18n:orders.paid]],
      "a helper that adds a scope" => ["scoped(:paid)", %w[i18n:orders.paid]],
      "a key passed around as data" => ["render(json: 'orders.paid')", %w[i18n:orders.paid]]
    }.each do |form, (expression, keys)|
      context "with #{form}" do
        let(:expression) { expression }

        it { is_expected.to match_array keys }
      end
    end
  end

  describe "locale files" do
    subject { graph.nodes.each_value.select { it[:kind] == :i18n_key && it[:props][:defined] }.to_h { [it[:name], it[:props][:locales]] } }

    let(:sources) do
      {
        "config/locales/en.yml" => "en:\n  title: Order\n", "config/locales/fr.yml" => "fr:\n  title: Commande\n", "config/locales/broken.yml" => "en:\n  title: [\n",
        "app/javascript/locales/de.json" => "{\"cart\": \"Korb\"}\n"
      }
    end

    it "reads each language, one named by its file, and skips a file that isn't YAML" do
      expect(subject).to eq("title" => %w[en fr], "cart" => %w[de])
    end
  end

  describe "feature flags" do
    let(:sources) { { "app/models/shop.rb" => "class Shop\n  def open? = Flipper.enabled?(:late_hours, self)\nend\n" } }

    it "links the code to the flag" do
      expect(targets("rb:Shop#open?", :uses_flag)).to eq ["flag:late_hours"]
    end

    context "when a spec turns them on with a tag" do
      let(:sources) { { "spec/shop_spec.rb" => "RSpec.describe Shop, flipper: :late_hours do\n  it(\"opens\", flipper: [:sundays, :holidays]) { expect(1).to eq 1 }\n  context(\"off\", flipper: []) { it(\"shuts\") { tag(flipper: :unrelated) } }\nend\n" } }

      it "links the spec to each flag" do
        expect(targets("spec:spec/shop_spec.rb", :uses_flag)).to eq %w[flag:late_hours flag:sundays flag:holidays]
      end
    end
  end

  describe "jobs and mailers" do
    let(:sources) do
      {
        "app/jobs/sync_job.rb" => "class SyncJob < ActiveJob::Base\n  def perform = 1\nend\n",
        "app/jobs/run_later_job.rb" => "class RunLaterJob < ActiveJob::Base\n  def perform(name) = name.constantize.call\nend\n",
        "app/services/tidy.rb" => "class Tidy\n  def self.call = 1\nend\n",
        "app/mailers/order_mailer.rb" => "class OrderMailer < ActionMailer::Base\n  def receipt = mail\nend\n",
        "app/views/order_mailer/receipt.html.erb" => "Thanks\n",
        "app/models/shop.rb" => "class Shop\n  def run\n    SyncJob.perform_later\n    RunLaterJob.perform_async(\"Tidy\")\n    OrderMailer.receipt.deliver_later\n  end\nend\n"
      }
    end

    it "follows a queued job to its perform, or to the service it names in a string" do
      expect(targets("rb:Shop#run", :dispatches)).to contain_exactly("rb:SyncJob#perform", "rb:RunLaterJob#perform", "rb:Tidy.call")
    end

    it "follows a mailer's class method to its action and template" do
      expect(targets("rb:Shop#run", :calls)).to include("rb:OrderMailer#receipt")
      expect(targets("rb:OrderMailer#receipt", :renders)).to eq ["view:app/views/order_mailer/receipt.html.erb"]
    end
  end

  describe "policies" do
    let(:sources) do
      {
        "app/models/order.rb" => "class Order < ActiveRecord::Base\nend\n",
        "app/policies/order_policy.rb" => "class OrderPolicy\n  def show? = true\n  def pay? = true\n  class Scope\n    def resolve = 1\n  end\nend\n",
        "app/controllers/orders_controller.rb" => "class OrdersController < ActionController::Base\n  def index = policy_scope(Order)\n  def show = authorize(Order.find(1))\n  def update = authorize(Order.find(1), :pay?)\nend\n"
      }
    end

    it "asks about the action, the named question or the scope" do
      expect(targets("rb:OrdersController#show", :calls)).to include("rb:OrderPolicy#show?")
      expect(targets("rb:OrdersController#update", :calls)).to include("rb:OrderPolicy#pay?")
      expect(targets("rb:OrdersController#index", :calls)).to include("rb:OrderPolicy::Scope#resolve")
    end
  end

  describe "templates" do
    let(:sources) do
      {
        "app/controllers/orders_controller.rb" => <<~RUBY,
          class OrdersController < ActionController::Base
            def show = render("orders/special")
            def update = render(:edit)
            def step = render("orders/steps/\#{params[:step]}")
            def print = render(template: "orders/printed", layout: "paper")
            def card = render(partial: "card")
          end
        RUBY
        "app/controllers/admin_controller.rb" => "class AdminController < ActionController::Base\n  def show = render(partial: \"badge\")\nend\n",
        **%w[orders/special orders/edit orders/steps/one orders/steps/two orders/printed orders/_card shared/_badge layouts/paper layouts/orders].to_h { ["app/views/#{it}.html.erb", "x\n"] }
      }
    end

    {
      "a path" => ["OrdersController#show", %w[orders/special]],
      "an action's name" => ["OrdersController#update", %w[orders/edit]],
      "a path known at runtime" => ["OrdersController#step", %w[orders/steps/one orders/steps/two]],
      "template and layout options" => ["OrdersController#print", %w[orders/printed layouts/paper]],
      "a partial beside the controller's views" => ["OrdersController#card", %w[orders/_card]],
      "a partial that lives somewhere else" => ["AdminController#show", %w[shared/_badge]],
      "the layout named after the controller" => ["OrdersController", %w[layouts/orders]]
    }.each do |form, (from, views)|
      it "finds #{form}" do
        expect(targets("rb:#{from}", :renders)).to match_array(views.map { "view:app/views/#{it}.html.erb" })
      end
    end
  end

  describe "factories" do
    let(:sources) do
      {
        "app/models/order.rb" => "class Order\nend\n", "app/models/user.rb" => "class User\nend\n",
        "spec/factories.rb" => <<~RUBY
          FactoryBot.define do
            factory :user, aliases: [:buyer]
            factory :sale, class: "Order" do
              association :buyer
              owner factory: :user
              factory :late_sale
            end
            factory :big_sale, parent: :sale
          end
        RUBY
      }
    end

    it "builds the class each one names or inherits" do
      expect(%w[user sale late_sale big_sale].flat_map { targets("factory:#{it}", :builds) }).to eq %w[rb:User rb:Order rb:Order rb:Order]
    end

    it "follows associations, by alias or by factory" do
      expect(graph.in_edges("factory:user", type: :uses_factory).pluck(:file, :line)).to eq [["spec/factories.rb", 4], ["spec/factories.rb", 5]]
    end
  end
end
