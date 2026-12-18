# Reads a profile again after the member fixed what stopped it (Connection#needs_check?): put the opt-in
# link back, or showed uploaded and downloaded again.
class Settings::Connections::ChecksController < Settings::Connections::BaseController
  rate_limit to: 5, within: 1.minute, with: -> { redirect_to settings_tracker_path(Current.user.connections.find(params[:connection_id]).site), alert: "Too many checks. Wait a minute and try again." }

  def create
    return redirect_to settings_tracker_path(@connection.site) unless @connection.profile?

    if Current.set(tracker_purpose: "check") { @connection.poll! }
      redirect_to settings_tracker_path(@connection.site), notice: "Found the link. Sherlock is tracking #{@connection.site.name} again."
    else
      redirect_to settings_tracker_path(@connection.site), alert: @connection.error_message
    end
  rescue Engines::Withheld => error
    redirect_to settings_tracker_path(@connection.site), alert: error.message
  end
end
