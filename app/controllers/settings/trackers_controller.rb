# One page per tracker, by slug. Everyone sees their own account on it, or how to add it. Admins also
# see this Sherlock's settings for the tracker below that: who can add it and how, the request interval,
# pausing, turning it off and its status checks. Admins can open every tracker, even one that's off.
class Settings::TrackersController < ApplicationController
  def show
    # Tracker pages used to live at /settings/trackers/<connection id>.
    return redirect_to settings_tracker_path(Current.user.connections.find(params[:slug]).site) if params[:slug].match?(/\A\d+\z/)

    @site = Site.where.not(tier: :unsupported).find_by!(slug: params[:slug])
    @connection = Current.user.connections.find_by(site: @site)
    raise ActiveRecord::RecordNotFound unless @connection || @site.available_to?(Current.user) || Current.user.is_admin?

    load_site_settings if Current.user.is_admin?
  end

  private
    def load_site_settings
      @key_count = @site.connections.where.not(credential: nil).count
      @granted_users = User.where(id: @site.site_grants.select(:user_id)).order(:username)
      @member_count = @site.connections.where.not(user: Current.user).count
      @status_targets = @site.status_targets.in_kind_order.to_a
      @latest_checks = StatusCheck.latest_by_target(@status_targets)
    end
end
