require "tmpdir"
require "codegraph/indexer"
require "codegraph/query"

RSpec.describe Codegraph::Indexer do
  subject(:graph) do
    Dir.mktmpdir do |root|
      sources.each do |path, body|
        FileUtils.mkdir_p(File.join(root, File.dirname(path)))
        File.write(File.join(root, path), body)
      end
      described_class.new(root:, log: nil).build
    end
  end

  let(:sources) do
    {
      "config/routes.rb" => "Rails.application.routes.draw do\n  namespace :admin do\n    namespace :accounts do\n      resource :avatar, only: :destroy\n    end\n  end\nend\n",
      "config/recurring.yml" => "production:\n  refresh:\n    class: RefreshJob\n    schedule: every hour\n",
      "config/importmap.rb" => "pin \"application\"\npin_all_from \"app/javascript/controllers\", under: \"controllers\"\npin_all_from \"app/javascript/models\", under: \"models\"\n",
      "app/channels/application_cable/connection.rb" => "module ApplicationCable\n  class Connection < ActionCable::Connection::Base\n    def connect = nil\n    def forgotten = nil\n  end\nend\n",
      "app/javascript/chart.jsx" => "export class Chart extends React.Component {\n  componentDidMount() {}\n  forgotten() {}\n}\n",
      "app/jobs/refresh_job.rb" => "class RefreshJob < ActiveJob::Base\n  def perform = nil\nend\n",
      "app/mailboxes/support_mailbox.rb" => "class SupportMailbox < ActionMailbox::Base\nend\n",
      "app/models/point.rb" => "class Point < Struct.new(:x, :y)\n  def sum = x + y\nend\n",
      "app/policies/audit_log_policy.rb" => "class AuditLogPolicy\n  def index? = true\nend\n",
      "app/controllers/admin/audit_logs_controller.rb" => "module Admin\n  class AuditLogsController < ActionController::Base\n    def index = authorize(:audit_log, :index?)\n  end\nend\n",
      "app/controllers/admin/accounts/avatars_controller.rb" => "module Admin\n  class Accounts::AvatarsController < ActionController::Base\n    def destroy = nil\n  end\nend\n",
      "app/views/layouts/application.html.erb" => "<%= vite_typescript_tag 'admin.tsx' %><%= javascript_include_tag '/legacy.js' %>",
      "app/javascript/application.js" => "import { cookie } from \"models/cookie\";\ncookie();\n",
      "app/javascript/legacy.js" => "window.legacy = true;\n",
      "app/javascript/models/cookie.js" => "export function cookie() {}\n",
      "app/javascript/models/stale.js" => "export function stale() {}\n",
      "app/javascript/controllers/menu_controller.js" => "export default class {}\n",
      "app/javascript/entrypoints/admin.tsx" => "import { Badge } from \"../badge\";\nexport const Page = (props: { n: number }) => <Badge n={props.n} />;\n",
      "app/javascript/badge.jsx" => "export const Badge = ({ n }) => <b>{n}</b>;\n"
    }
  end

  def users(id) = graph.in_edges(id).reject { %i[contains exports].include?(it[:type]) }.pluck(:from)

  def unused(kind) = Codegraph::Query.new(graph).unused(kind:)

  it "reads class names from YAML config and finds mailboxes by convention" do
    expect(users("rb:RefreshJob")).to eq ["file:config/recurring.yml"]
    expect(unused("class")).not_to match(/RefreshJob|SupportMailbox|ActionView/)
  end

  it "indexes a class inheriting from Struct.new" do
    expect(graph.node?("rb:Point#x")).to be(true)
    expect(graph.node("rb:Point")[:props][:superclass]).to eq "Struct"
  end

  it "resolves a namespace that exists only as a directory" do
    expect(users("rb:Admin::Accounts::AvatarsController#destroy")).to include("route:DELETE /admin/accounts/avatar(.:format)")
  end

  it "links a headless policy" do
    expect(users("rb:AuditLogPolicy#index?")).to eq ["rb:Admin::AuditLogsController#index"]
  end

  it "resolves importmap names, Stimulus controllers and script tags" do
    expect(users("js:app/javascript/models/cookie.js")).to include("js:app/javascript/application.js")
    expect(unused("js_module").lines.drop(1).join).to include("stale.js")
    expect(unused("js_module").lines.first).to start_with("2 with no references")
  end

  it "follows JSX elements to their components" do
    expect(users("js:app/javascript/badge.jsx#Badge")).to eq ["js:app/javascript/entrypoints/admin.tsx#Page"]
  end

  it "doesn't call methods the framework invokes unused" do
    expect(unused("method")).to include("Connection#forgotten")
    expect(unused("method")).not_to include("Connection#connect")
    expect(unused("js_function")).to include("Chart.forgotten")
    expect(unused("js_function")).not_to include("Chart.componentDidMount")
  end

  it "indexes an app without app/javascript" do
    sources.reject! { |path, _| path.start_with?("app/javascript", "config/importmap") }

    expect(graph.node?("rb:RefreshJob")).to be(true)
  end
end
