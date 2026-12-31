# whatstatus.info, the apex: the public Status page, with only the sites an admin put on it
# (sites.is_status_public), the docs of its JSON API (Whatstatus::StatusesController) under /api, and the
# old WhatStatus page under /about.
class WhatstatusController < ApplicationController
  allow_unauthenticated_access
  layout "whatstatus"

  def show
    @history = StatusHistory.new(range: "90d", sites: Site.where(is_status_public: true))
    @checked_at = StatusTarget.where(is_enabled: true, site: Site.where(is_status_public: true)).maximum(:checked_at)
  end

  def api
  end

  def about
    render layout: false
  end
end
