require "codegraph/rails/routes"
require_relative "../support/source_tree"

# Expected lists were checked against Rails 8.1, Devise 5 and Doorkeeper 5.9 drawing the same files.
RSpec.describe Codegraph::Rails::Routes do
  subject { described_class.new(root:).routes.map { |route| "#{route[:helper]} #{route[:verb]} #{route[:path].delete_suffix('(.:format)')} #{endpoint(route)}".strip } }

  let(:root) { Dir.mktmpdir }
  let(:files) { {} }

  before { write_sources(root, "config/routes.rb" => "Rails.application.routes.draw do\n#{drawn}\nend\n", **files) }

  after { FileUtils.remove_entry(root) }

  def endpoint(route) = route[:mount] || (route[:controller] && "#{route[:controller]}##{route[:action]}")

  context "with resources" do
    let(:drawn) { "resources :orders" }

    it "draws the seven actions" do
      expect(subject).to eq [
        "orders GET /orders orders#index", "POST /orders orders#create", "new_order GET /orders/new orders#new", "edit_order GET /orders/:id/edit orders#edit",
        "order GET /orders/:id orders#show", "PATCH /orders/:id orders#update", "PUT /orders/:id orders#update", "DELETE /orders/:id orders#destroy"
      ]
    end
  end

  context "with a singular resource" do
    let(:drawn) { "resource :profile" }

    it "draws it without an id, on the plural controller" do
      expect(subject).to eq [
        "new_profile GET /profile/new profiles#new", "edit_profile GET /profile/edit profiles#edit", "profile GET /profile profiles#show",
        "PATCH /profile profiles#update", "PUT /profile profiles#update", "DELETE /profile profiles#destroy", "POST /profile profiles#create"
      ]
    end
  end

  context "with options that rename a resource" do
    let(:drawn) { "resources :orders, path: 'sales', controller: 'deals', as: :bargains, param: :slug, except: %i[new edit update destroy create]" }

    it { is_expected.to eq ["bargains GET /sales deals#index", "bargain GET /sales/:slug deals#show"] }
  end

  context "with several resources at once" do
    let(:drawn) { "resources :orders, :items, only: :index" }

    it { is_expected.to eq ["orders GET /orders orders#index", "items GET /items items#index"] }
  end

  context "with an uncountable name" do
    let(:drawn) { "resources :equipment, only: %i[index show]" }

    it { is_expected.to eq ["equipment_index GET /equipment equipment#index", "equipment GET /equipment/:id equipment#show"] }
  end

  context "with nested resources and extra actions" do
    let(:drawn) do
      <<~RUBY
        resources :orders, only: [] do
          member { post :pay }
          collection { get :late }
          get :print, on: :member
          get :draft, on: :new
          get :notes
          resources :items, only: %i[index show]
          namespace :admin do
            resources :refunds, only: :index
          end
        end
      RUBY
    end

    it "gives each the ids and helper names above it" do
      expect(subject).to eq [
        "pay_order POST /orders/:id/pay orders#pay", "late_orders GET /orders/late orders#late", "print_order GET /orders/:id/print orders#print",
        "draft_new_order GET /orders/new/draft orders#draft", "order_notes GET /orders/:order_id/notes orders#notes",
        "order_items GET /orders/:order_id/items items#index", "order_item GET /orders/:order_id/items/:id items#show",
        "order_admin_refunds GET /orders/:order_id/admin/refunds admin/refunds#index"
      ]
    end
  end

  context "with shallow nesting" do
    let(:drawn) do
      <<~RUBY
        resources :orders, only: [], shallow: true do
          resources :items, only: %i[index show] do
            resources :notes, only: %i[index show]
          end
        end
        scope shallow_path: "s", shallow_prefix: "s" do
          shallow do
            resources :trips, only: [] do
              resources :stops, only: :show
            end
          end
        end
      RUBY
    end

    it "drops the parents of whatever has an id of its own" do
      expect(subject).to eq [
        "item_notes GET /items/:item_id/notes notes#index", "note GET /notes/:id notes#show",
        "order_items GET /orders/:order_id/items items#index", "item GET /items/:id items#show", "s_stop GET /s/stops/:id stops#show"
      ]
    end
  end

  context "with namespaces and scopes" do
    let(:drawn) do
      <<~RUBY
        namespace :admin, path: "staff" do
          root to: "home#index"
          get "report", to: "/reports#show"
          resources :users, only: :index
        end
        scope "/v1", module: "api", as: "api" do
          get "ping", to: "status#ping"
        end
        scope path: "shop", controller: "carts" do
          get "cart", action: :show
          post :empty
        end
        controller :pages do
          get "about-us", action: :about
        end
        scope only: :index do
          resources :logs
        end
        scope except: %i[new edit create update destroy index] do
          resources :files
          resource :theme
        end
      RUBY
    end

    it "adds their path, module and name" do
      expect(subject).to eq [
        "admin_root GET /staff admin/home#index", "admin_report GET /staff/report reports#show", "admin_users GET /staff/users admin/users#index",
        "api_ping GET /v1/ping api/status#ping", "cart GET /shop/cart carts#show", "empty POST /shop/empty carts#empty",
        "about_us GET /about-us pages#about", "logs GET /logs logs#index", "file GET /files/:id files#show", "theme GET /theme themes#show"
      ]
    end
  end

  context "with every way of naming an endpoint" do
    let(:drawn) do
      <<~RUBY
        root "home#index"
        get "photos/show"
        get "a" => "letters#a"
        get "b", to: "letters#b", as: :second
        get "c", controller: "letters", action: "c"
        get "d", to: redirect("/a")
        get "e", to: ->(env) { [200, {}, []] }
        get "f(/:page)", to: "letters#f"
        get "g.json", to: "letters#g", format: false
        get "h", to: "letters#h", format: true
        match "i", to: "letters#i", via: %i[get post]
        match "j", to: "letters#j", via: :all
        get "*rest", to: "letters#lost"
        get "m", to: "letters#m", defaults: { format: "json" }
      RUBY
    end

    it "finds the controller and action, when there is one" do
      expect(subject).to eq [
        "root GET / home#index", "photos_show GET /photos/show photos#show", "a GET /a letters#a", "second GET /b letters#b", "c GET /c letters#c",
        "d GET /d", "e GET /e", "GET /f(/:page) letters#f", "GET /g.json letters#g", "h GET /h.:format letters#h", "i GET|POST /i letters#i", "j  /j letters#j",
        "GET /*rest letters#lost", "m GET /m letters#m"
      ]
    end
  end

  context "with concerns" do
    let(:drawn) do
      <<~RUBY
        concern :commentable do
          resources :comments, only: :index
        end
        concern(:shared) { get :share, on: :member }
        resources :posts, only: [], concerns: %i[commentable shared]
        resource :wall, only: [], concerns: :commentable
        resources :photos, only: [] do
          concerns :commentable
        end
      RUBY
    end

    it "draws them inside each resource that asks" do
      expect(subject).to eq [
        "post_comments GET /posts/:post_id/comments comments#index", "share_post GET /posts/:id/share posts#share",
        "wall_comments GET /wall/comments comments#index", "photo_comments GET /photos/:photo_id/comments comments#index"
      ]
    end
  end

  context "with constraints and defaults" do
    let(:drawn) do
      <<~RUBY
        constraints subdomain: "api" do
          get "a", to: "letters#a"
        end
        constraints ->(request) { request.local? } do
          get "b", to: "letters#b"
        end
        defaults format: :json do
          get "c", to: "letters#c"
        end
        resources :orders, only: :show, id: /\\d+/
      RUBY
    end

    it { is_expected.to eq ["a GET /a letters#a", "b GET /b letters#b", "c GET /c letters#c", "order GET /orders/:id orders#show"] }
  end

  context "with paths renamed for actions" do
    let(:drawn) { "resources :orders, only: %i[new edit], path_names: { new: 'make', edit: 'change' }" }

    it { is_expected.to eq ["new_order GET /orders/make orders#new", "edit_order GET /orders/:id/change orders#edit"] }
  end

  context "with every resource's paths renamed at once" do
    let(:drawn) { "resources_path_names new: 'make'\nresources :orders, only: :new" }

    it { is_expected.to eq ["new_order GET /orders/make orders#new"] }
  end

  context "with a root inside a resource and a namespace" do
    let(:drawn) { "resources(:shops, only: []) { root to: 'home#show' }\nnamespace(:admin) { root to: 'home#index' }" }

    it { is_expected.to eq ["shops_root GET /shops home#show", "admin_root GET /admin admin/home#index"] }
  end

  context "with direct and resolve, which only make helpers" do
    let(:drawn) { "direct(:home) { '/' }\nresolve('Basket') { [:basket] }\nget 'a', to: 'b#c'" }

    it { is_expected.to eq ["a GET /a b#c"] }
  end

  context "with an action named after an arrow" do
    let(:drawn) { "controller(:home) { get 'about' => :company }" }

    it { is_expected.to eq ["about GET /about home#company"] }
  end

  context "with an endpoint in parentheses and no name" do
    let(:drawn) { "get 'a', to: ('b#c'), as: nil, defaults: { page: 1 }" }

    it { is_expected.to eq ["GET /a b#c"] }
  end

  context "with mounted engines" do
    let(:drawn) do
      <<~RUBY
        mount Sidekiq::Web => "/sidekiq"
        mount Billing::Engine, at: "/billing"
        mount Api::Root, at: "/api", as: :service
      RUBY
    end

    it { is_expected.to eq ["sidekiq_web  /sidekiq Sidekiq::Web", "billing  /billing Billing::Engine", "service  /api Api::Root"] }
  end

  context "with routes written in plain Ruby" do
    let(:drawn) do
      <<~RUBY
        %w[red blue].each do |color|
          get "paint/\#{color}", to: "paints#\#{color}", as: :"\#{color}_paint"
        end
        limited = { only: :index }
        resources :orders, **limited
        if Rails.env.development?
          get "debug", to: "debug#show"
        else
          get "live", to: "live#show"
        end
      RUBY
    end

    it "follows loops, variables and every branch" do
      expect(subject).to eq [
        "red_paint GET /paint/red paints#red", "blue_paint GET /paint/blue paints#blue", "orders GET /orders orders#index",
        "debug GET /debug debug#show", "live GET /live live#show"
      ]
    end
  end

  context "with routes drawn from another file" do
    let(:drawn) { "namespace(:admin) { draw :reports }" }
    let(:files) { { "config/routes/reports.rb" => "resources :reports, only: :index\n" } }

    it { is_expected.to eq ["admin_reports GET /admin/reports admin/reports#index"] }

    it "locates each route in the file that declares it" do
      expect(described_class.new(root:).routes.first).to include(file: "config/routes/reports.rb", line: 1)
    end
  end

  context "with Devise" do
    let(:drawn) { "devise_for :users" }
    let(:files) { { "app/models/user.rb" => "class User < ApplicationRecord\n  devise #{modules}\nend\n" } }
    let(:modules) { ":database_authenticatable" }

    it "draws signing in and out" do
      expect(subject).to eq [
        "new_user_session GET /users/sign_in devise/sessions#new", "user_session POST /users/sign_in devise/sessions#create", "destroy_user_session DELETE /users/sign_out devise/sessions#destroy"
      ]
    end

    context "when the model uses more modules" do
      let(:modules) { ":registerable, :recoverable, :confirmable, :lockable, :omniauthable, omniauth_providers: %i[google]" }

      it "draws what each one needs" do
        expect(subject).to contain_exactly(
          "cancel_user_registration GET /users/cancel devise/registrations#cancel", "new_user_registration GET /users/sign_up devise/registrations#new",
          "edit_user_registration GET /users/edit devise/registrations#edit", "user_registration PATCH /users devise/registrations#update", "PUT /users devise/registrations#update",
          "DELETE /users devise/registrations#destroy", "POST /users devise/registrations#create",
          "new_user_password GET /users/password/new devise/passwords#new", "edit_user_password GET /users/password/edit devise/passwords#edit",
          "user_password PATCH /users/password devise/passwords#update", "PUT /users/password devise/passwords#update", "POST /users/password devise/passwords#create",
          "new_user_confirmation GET /users/confirmation/new devise/confirmations#new", "user_confirmation GET /users/confirmation devise/confirmations#show", "POST /users/confirmation devise/confirmations#create",
          "new_user_unlock GET /users/unlock/new devise/unlocks#new", "user_unlock GET /users/unlock devise/unlocks#show", "POST /users/unlock devise/unlocks#create",
          "user_google_omniauth_authorize POST /users/auth/google devise/omniauth_callbacks#passthru", "user_google_omniauth_callback GET|POST /users/auth/google/callback devise/omniauth_callbacks#google"
        )
      end
    end

    {
      "password_expirable" => ["user_password_expired GET /users/password_expired devise/password_expired#show", "PATCH /users/password_expired devise/password_expired#update", "PUT /users/password_expired devise/password_expired#update"],
      "paranoid_verification" => ["user_paranoid_verification_code GET /users/verification_code devise/paranoid_verification_code#show", "PATCH /users/verification_code devise/paranoid_verification_code#update", "PUT /users/verification_code devise/paranoid_verification_code#update"],
      "masqueradable" => ["user_masquerade_index GET /users/masquerade devise/masquerades#show", "back_user_masquerade_index GET /users/masquerade/back devise/masquerades#back"]
    }.each do |extension, expected|
      context "when the model is #{extension}" do
        let(:modules) { ":#{extension}" }

        it { is_expected.to eq expected }
      end
    end

    context "when the model signs in with magic links" do
      let(:modules) { ":magic_link_authenticatable" }

      it "adds the link to the session's routes" do
        expect(subject).to include("user_magic_link GET /users/magic_link devise/magic_links#show", "new_user_session GET /users/sign_in devise/sessions#new")
      end
    end

    context "when the model uses Authy" do
      let(:modules) { ":authy_authenticatable" }

      it "draws checking and turning on the second factor" do
        expect(subject).to include("user_verify_authy GET /users/verify_authy devise/devise_authy#GET_verify_authy", "user_enable_authy GET /users/enable_authy devise/devise_authy#GET_enable_authy", "user_request_sms POST /users/request-sms devise/devise_authy#request_sms")
      end
    end

    context "when the app renames paths and controllers" do
      let(:modules) { ":database_authenticatable, :recoverable" }
      let(:drawn) { "devise_for :users, path: 'account', skip: :passwords, controllers: { sessions: 'sessions' }, path_names: { sign_in: 'login', sign_out: 'logout' }" }

      it "draws them where the app says" do
        expect(subject).to eq [
          "new_user_session GET /account/login sessions#new", "user_session POST /account/login sessions#create", "destroy_user_session DELETE /account/logout sessions#destroy"
        ]
      end
    end

    context "when routes are inside devise_scope or authenticate" do
      let(:drawn) { "devise_scope(:user) { get 'login', to: 'sessions#new' }\nauthenticate(:user) { get 'home', to: 'home#show' }" }

      it { is_expected.to eq ["login GET /login sessions#new", "home GET /home home#show"] }
    end

    context "when the model isn't in the app" do
      let(:files) { {} }

      it { is_expected.to be_empty }
    end
  end

  context "with Doorkeeper" do
    let(:drawn) { "use_doorkeeper" }

    it "draws the OAuth endpoints" do
      expect(subject).to include(
        "native_oauth_authorization GET /oauth/authorize/native doorkeeper/authorizations#show", "oauth_authorization GET /oauth/authorize doorkeeper/authorizations#new",
        "POST /oauth/authorize doorkeeper/authorizations#create", "oauth_token POST /oauth/token doorkeeper/tokens#create", "oauth_revoke POST /oauth/revoke doorkeeper/tokens#revoke",
        "oauth_applications GET /oauth/applications doorkeeper/applications#index", "oauth_token_info GET /oauth/token/info doorkeeper/token_info#show"
      )
    end
  end

  context "without a routes file" do
    subject { described_class.new(root: File.join(root, "elsewhere")).routes }

    let(:drawn) { "" }

    it { is_expected.to be_empty }
  end
end
