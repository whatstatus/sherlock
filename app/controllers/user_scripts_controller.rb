# Sherlock's one user script, for Tampermonkey, Violentmonkey or Greasemonkey, with a parser for each
# tracker that has one (Site#is_user_script_supported). Its address ends in .user.js, so opening it shows
# their install dialog. The same script at sherlock.js is for reading: managers leave that address alone. It holds no token: the script picks that up on the member's own Sherlock pages
# (user_scripts/_setup).
class UserScriptsController < ApplicationController
  allow_unauthenticated_access
  # A script served to a GET is what the cross-origin JavaScript check refuses, but this one is meant to
  # be installed from anywhere and holds nothing secret.
  skip_forgery_protection

  # The script names the host it was downloaded from as where it sends stats, so only the app's own host
  # serves it, not the apex status page (config.hosts lets both in).
  def show
    return head :not_found unless request.host == Rails.configuration.x.app_host

    # A tracker this release has no parser for is skipped: a deploy seeds new trackers while the previous
    # release still serves.
    @sites = Site.where(is_user_script_supported: true).order(:slug)
      .select { lookup_context.exists?("user_scripts/parsers/#{_1.slug}", [], true) }
    render formats: :js, content_type: params[:source] ? "text/plain" : "text/javascript"
  end
end
