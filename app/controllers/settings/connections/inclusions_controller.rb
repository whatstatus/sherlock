# Counts a tracker in the dashboard's totals, or leaves it out. Its own pages don't change.
class Settings::Connections::InclusionsController < Settings::Connections::BaseController
  def create
    @connection.update!(is_included_in_totals: true)
    redirect_back_or_to settings_tracker_path(@connection.site), notice: "#{@connection.site.display_name} counts in your totals again."
  end

  def destroy
    @connection.update!(is_included_in_totals: false)
    redirect_back_or_to settings_tracker_path(@connection.site), notice: "#{@connection.site.display_name} no longer counts in your totals.", status: :see_other
  end
end
