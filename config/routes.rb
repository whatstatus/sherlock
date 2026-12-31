Rails.application.routes.draw do
  # The apex whatstatus.info (whatstatus.localhost in development) is the Status page for anyone,
  # with the old WhatStatus page under /about and the page's JSON API, documented on /api.
  constraints(host: /\Awhatstatus\.(info|localhost)\z/) do
    root "whatstatus#show", as: :whatstatus_root
    get "about" => "whatstatus#about", as: :whatstatus_about
    get "api" => "whatstatus#api", as: :whatstatus_api
    get "api/status" => "whatstatus/statuses#show", as: :whatstatus_api_status, format: false, defaults: { format: :json }
  end
  root "landings#show"

  resource :first_run, only: %i[show create]
  resource :session, only: %i[new create destroy]
  get "join" => "joins#new", as: :new_join
  get "join/:code" => "joins#show", as: :join
  post "join/:code" => "joins#create"
  scope "join/:code", as: :join, module: :joins do
    resource :profile, only: %i[create destroy]
    resource :check, only: :create
  end
  # Members put this link on their tracker profile to opt in. It only explains itself.
  get "opt-in/:code" => "opt_ins#show", as: :opt_in
  resource :password, only: %i[edit update]
  resource :privacy, only: :show, controller: "privacy"

  namespace :onboarding do
    resource :welcome, only: %i[show update]
    resource :preferences, only: %i[show update]
    resource :completion, only: %i[show create]
  end

  resource :tracker_selection, only: %i[show update], path: "trackers/add"
  scope "trackers/add/:site_slug", as: :site do
    resource :connection, only: %i[new create], path: "", module: :sites
    scope module: :sites do
      resource :profile, only: %i[create destroy]
      resource :check, only: :create
      # A tracker set up with the user script, waiting for its first update.
      resource :pending_connection, only: :destroy, path: "waiting"
    end
  end

  resource :dashboard, only: :show
  resource :refresh, only: :create
  resources :dismissals, only: :create
  resources :connections, only: :show, path: "trackers" do
    resource :history, only: :show, module: :connections
  end
  resource :comparison, only: :show, path: "compare" do
    resources :pins, only: %i[create destroy], module: :comparisons
  end
  resource :leaderboard, only: :show
  # Whether each checked site's website, tracker and IRC were up. Every member sees every check.
  resource :status, only: :show
  resource :share, only: :show

  namespace :settings do
    root to: redirect("/settings/trackers")
    resource :tracker_order, only: :update
    # One page per tracker, by slug: the user's own account on it, and for admins this Sherlock's settings for it.
    resources :trackers, only: :show, param: :slug
    resources :connections, only: %i[index destroy], path: "trackers" do
      scope module: :connections do
        resource :key, only: %i[edit update]
        resource :color, only: :update
        resource :pause, only: %i[create destroy]
        resource :inclusion, only: %i[create destroy]
        resource :history_import, only: %i[create destroy]
        resource :poll, only: :create
        resource :check, only: :create
      end
    end
    resources :qui_connections, only: %i[index create update destroy], path: "qui" do
      post :poll, on: :collection
    end
    resource :preferences, only: %i[edit update]
    # Status alerts for the checks on /status.
    resource :notifications, only: %i[show update] do
      resources :channels, only: %i[update destroy], param: :kind, controller: "notification_channels" do
        resource :test, only: :create, controller: "notification_tests"
      end
    end
    # Setting up the user script, and unlinking every browser it was linked in.
    resource :user_script, only: :show, path: "user-script"
    resource :user_script_token, only: :destroy
    resource :developer, only: :show, controller: "developer" do
      resource :metrics_token, only: %i[create destroy]
      resource :trmnl_token, only: %i[create destroy]
    end
    resources :invites, only: %i[index create destroy], param: :code
    resource :account, only: %i[show destroy]
    resource :privacy, only: :update
    resources :sessions, only: :destroy
    resource :other_sessions, only: :destroy
    resource :data, only: :show, controller: "data"
    resource :export, only: :show
    resource :import, only: :create
  end

  namespace :admin do
    root to: redirect("/admin/users")
    resources :setup_skips, only: :create
    resources :users, only: %i[index show update] do
      scope module: :users do
        resource :password_reset, only: :create
        resource :disable, only: %i[create destroy]
        resource :branch_disable, only: :create
        resources :grants, only: %i[create destroy], param: :slug
        resources :integration_grants, only: %i[create destroy], param: :slug
      end
    end
    resources :invites, only: %i[index create update destroy], param: :code
    resources :problems, only: :index
    resources :connections, only: [] do
      resource :stop, only: :create, module: :connections
    end
    # Each tracker's own settings live on its page in Settings (Settings::TrackersController).
    get "sites", to: redirect("/admin/trackers"), as: :old_sites
    get "sites/:slug", to: redirect("/settings/trackers/%{slug}"), as: :old_site
    resources :sites, only: %i[index update], param: :slug, path: "trackers" do
      scope module: :sites do
        resource :setup, only: %i[new create]
        resource :pause, only: %i[create destroy]
        resources :status_targets, only: :update, param: :kind
        resource :status_test, only: :create
      end
    end
    # The status page used to live here.
    get "status", to: redirect("/status")
    resource :settings, only: %i[show update]
    resource :notification_usage, only: :show
    resources :integrations, only: :update, param: :slug
  end

  mount MissionControl::Jobs::Engine, at: "/jobs"

  if Rails.env.development?
    get "dev/session" => "dev/sessions#show"
  end

  get "up" => "rails/health#show", as: :rails_health_check
  get "manifest" => "rails/pwa#manifest", as: :pwa_manifest

  # Each user's own stats for their Prometheus and their TRMNL display. The bearer token says whose, so the
  # paths have no id.
  namespace :users do
    resource :metrics, only: :show
    resource :trmnl, only: :show
  end

  # User scripts that read trackers Sherlock can't ask itself, in the member's browser, and where they
  # send what they read. The token in the request says whose, so the path has no id.
  get "user-scripts/sherlock.user.js" => "user_scripts#show", as: :user_script, format: false
  get "user-scripts/sherlock.js" => "user_scripts#show", as: :user_script_source, format: false, defaults: { source: true }
  post "user-scripts/reports" => "user_scripts/reports#create", as: :user_script_reports
  post "user-scripts/history" => "user_scripts/histories#create", as: :user_script_history
  post "user-scripts/history/decline" => "user_scripts/histories#decline", as: :decline_user_script_history

  # Sherlock's own metrics, for our Prometheus on the private network. Anyone else gets a 404.
  # Checks the direct peer, not request.ip, and refuses anything that came through the public proxy,
  # so a proxy that forwards from a private address can't open it up.
  constraints(->(request) {
    request.headers["X-Forwarded-For"].blank? && IPAddr.new(request.remote_addr).then { _1.private? || _1.loopback? }
  }) do
    mount Yabeda::Prometheus::Exporter => "/metrics"
  end
end
