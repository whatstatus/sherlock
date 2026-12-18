# Sets a tracker up, from its tracker page and the setup on the dashboard, with two questions. The admin's
# own account: their key, which Sherlock tests first, or the user script. Other members: who may add the
# tracker (availability: only people the admin picks, or everyone they invite), and how (key_owner): their
# own key, an opt-in link the admin's key reads, or the user script. A tracker only offers what it can do
# (Site#key_owner_possible?), and the admin's stats only come from the script while members' do too.
class Admin::Sites::SetupsController < Admin::Sites::BaseController
  rate_limit to: 5, within: 1.minute, only: :create, with: -> { redirect_to new_admin_site_setup_path(params[:site_slug]), alert: "Too many tests. Wait a minute and try again." }

  def new
  end

  def create
    # Only the script sends the tracker nothing, so everything else needs the staff contact first.
    return redirect_to dashboard_path, alert: "Add a contact for tracker staff first." if InstanceSetting.tracker_contact.blank? && !script_only?

    check_choices!
    case key_owner
    when "instance" then set_up_opt_in
    when "user_script" then set_up_user_script
    else set_up_with_own_keys
    end
    redirect_to after_setup_path, notice: notice
  rescue Engines::Error => error
    flash[:setup_error] = error.message
    redirect_to from_dashboard? ? dashboard_path(setup_site: @site.slug, **choices) : new_admin_site_setup_path(@site, **choices)
  end

  private
    def you = params[:you].to_s
    def availability = params[:availability].to_s
    def key_owner = params[:key_owner].to_s

    def choices
      params.permit(:you, :availability, :key_owner).to_h.symbolize_keys
    end

    def script_only?
      you == "script"
    end

    def from_dashboard?
      params[:from] == "dashboard"
    end

    def own_connection
      @own_connection ||= Current.user.connections.find_by(site: @site)
    end

    def api_key
      @site.credential_from(params.fetch(:connection, {}).permit(:api_key, :username))
    end

    def check_choices!
      raise Engines::Error, "Choose who else can add #{@site.name}." unless %w[granted everyone].include?(availability)
      raise Engines::Error, "Choose how other members track #{@site.name}." unless Site::MEMBER_METHODS.key?(key_owner)
      raise Engines::Error, @site.key_owner_impossible_reason(key_owner) unless @site.key_owner_possible?(key_owner)
      raise Engines::Error, "Choose how Sherlock reads your own account." unless %w[key script].include?(you)
      raise Engines::Error, @site.key_owner_impossible_reason("member") if you == "key" && @site.user_script?
      raise Engines::Error, "Your own stats can only come from the user script while other members use it too." if you == "script" && key_owner != "user_script"
      raise Engines::Error, "The script only reports for members. Sherlock reads your own #{@site.name} account with your #{@site.key_name}." if you == "script" && own_account_needs_key?
    end

    # MyAnonamouse: the script reports for members only, so the admin's own account has to be read with their
    # cookie. Offering the script there would end in a first report Sherlock refuses.
    def own_account_needs_key?
      @site.session_cookie_credential? && !@site.user_script?
    end

    # The admin's key is needed when there's none on their account yet, and replaces it when given.
    def key_needed?
      own_connection.nil? || own_connection.credential.nil?
    end

    def require_key!
      raise Engines::Error, "Enter your #{@site.name} #{@site.key_name}." if key_needed? && api_key.blank?
    end

    def save_own_key!(stats)
      if own_connection
        own_connection.reload.replace_key!(api_key) if key_needed? || api_key.present?
      else
        Connection.connect!(user: Current.user, site: @site, api_key:, stats:)
      end
    end

    # Site#use_instance_key! tests the key and reads the admin's own account with it, if it's on here.
    def set_up_opt_in
      @site.use_instance_key!(params.dig(:connection, :api_key))
      @site.update_availability!(availability)
      Connection.connect_key_owner!(user: Current.user, site: @site) unless own_connection
    end

    # The admin's key is tested first, so a refused key changes nothing. Members who opted in or used the
    # script are asked for their own key.
    def set_up_with_own_keys
      require_key!
      stats = @site.adapter.fetch(api_key) unless own_connection
      Site.transaction do
        @site.use_member_keys! unless @site.member_key?
        @site.update_availability!(availability)
        save_own_key!(stats)
      end
    end

    # Members' keys are deleted and they're asked to install the script. The admin's account keeps their
    # key, or joins them on the script and comes in with its first update.
    def set_up_user_script
      if you == "key"
        require_key!
        stats = @site.adapter.fetch(api_key) unless own_connection
      end
      Site.transaction do
        @site.update_availability!(availability)
        @site.use_user_script!(keep: (Current.user if you == "key"))
        save_own_key!(stats) if you == "key"
      end
    end

    def after_setup_path
      return new_site_connection_path(site_slug: @site.slug) if you == "script" && own_connection.nil?

      from_dashboard? ? dashboard_path : settings_tracker_path(@site)
    end

    def notice
      members = availability == "everyone" ? "People you invite track it with #{Site::MEMBER_METHODS.fetch(key_owner)}." : "Only people you pick can add it."
      mine = you == "script" && own_connection.nil? ? " Install the user script to add your own account." : ""
      "#{@site.name} is set up. #{members}#{mine}"
    end
end
