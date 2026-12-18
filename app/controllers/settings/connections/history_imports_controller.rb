# The member's choice about history their tracker shows them (Connection#import_history!). Turning it on
# makes the user script send it with its next report. Turning it off removes what was imported, which only
# happens here, never through the script.
class Settings::Connections::HistoryImportsController < Settings::Connections::BaseController
  def create
    @connection.update!(history_import: :wanted)
    redirect_back_or_to settings_tracker_path(@connection.site), notice: "#{@connection.site.display_name}'s history arrives with the next update."
  end

  def destroy
    @connection.remove_history!
    redirect_back_or_to settings_tracker_path(@connection.site), notice: "Imported history removed.", status: :see_other
  end
end
