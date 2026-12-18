class Settings::Connections::PausesController < Settings::Connections::BaseController
  def create
    @connection.pause!
    redirect_back_or_to settings_tracker_path(@connection.site), notice: "Paused #{@connection.site.display_name}. Sherlock won't update it until you resume."
  end

  def destroy
    @connection.resume!
    redirect_back_or_to settings_tracker_path(@connection.site), notice: "Resumed #{@connection.site.display_name}.", status: :see_other
  end
end
