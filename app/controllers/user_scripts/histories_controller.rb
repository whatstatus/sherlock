# History a tracker shows the member, like PassThePopcorn's stats tab, which their user script imports
# once they agree (Connection#import_history!), or the member's no to it. The script only ever adds.
class UserScripts::HistoriesController < UserScripts::BaseController
  before_action :set_connection

  def create
    points = params.permit(points: %i[at uploaded downloaded bonus_points]).fetch(:points, [])
    answer(added: @connection.import_history!(points, user_id: params[:user_id].to_s))
  rescue Engines::Error, ArgumentError => error
    answer(error: error.message, status: :unprocessable_entity)
  rescue ActiveRecord::RangeError
    answer(error: "Those numbers are too large.", status: :unprocessable_entity)
  end

  def decline
    @connection.update!(history_import: :declined) if @connection.history_undecided?
    answer(history: @connection.history_import)
  end

  private
    def set_connection
      site = script_site
      @connection = @user.connections.find_by(site:) if site
      answer(error: "Add #{site&.name || "this tracker"} on Sherlock first.", status: :not_found) unless @connection&.reported?
    end
end
