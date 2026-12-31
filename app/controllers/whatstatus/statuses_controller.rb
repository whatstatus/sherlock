# The public status API, documented on whatstatus.info/api: what the public Status page shows, as JSON,
# without a token. Web pages on other hosts may read it too.
class Whatstatus::StatusesController < ActionController::Base
  before_action { response.set_header("Access-Control-Allow-Origin", "*") }
  rate_limit to: 60, within: 1.minute,
    with: -> { render json: { error: "Too many requests. Wait a minute and try again." }, status: :too_many_requests }

  def show
    expires_in 1.minute, public: true
    @history = StatusHistory.new(range: "90d", sites: Site.where(is_status_public: true))
  end
end
