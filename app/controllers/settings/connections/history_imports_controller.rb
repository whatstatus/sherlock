# The member's choice about history their tracker shows them (Connection#import_history!). Turning it on
# makes the user script send it with its next report. Turning it off stops that and keeps what was imported.
class Settings::Connections::HistoryImportsController < Settings::Connections::BaseController
  def create
    @connection.update!(history_import: :wanted, history_imported_at: nil)
    redirect_back_or_to settings_tracker_path(@connection.site), notice: "#{@connection.site.display_name}'s history arrives with the next update."
  end

  def destroy
    @connection.update!(history_import: :declined)
    redirect_back_or_to settings_tracker_path(@connection.site), notice: "History import turned off. Imported updates stay.", status: :see_other
  end
end
