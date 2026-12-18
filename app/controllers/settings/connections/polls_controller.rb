class Settings::Connections::PollsController < Settings::Connections::BaseController
  rate_limit to: 5, within: 1.minute, with: -> { redirect_back_or_to settings_connections_path, alert: "Too many tests. Wait a minute and try again." }

  def create
    if @connection.reported?
      return redirect_back_or_to settings_tracker_path(@connection.site), notice: "#{@connection.site.name} updates come from the user script in your browser."
    elsif !@connection.updatable_now?
      return redirect_back_or_to settings_tracker_path(@connection.site), notice: "Sherlock reads #{@connection.site.name} profiles once an hour."
    elsif @connection.recently_polled?
      return redirect_back_or_to settings_tracker_path(@connection.site), notice: "#{@connection.site.name} was updated #{helpers.time_ago_in_words(@connection.polled_at)} ago. Try again later."
    end

    case @connection.poll!
    when true
      redirect_back_or_to settings_tracker_path(@connection.site), notice: "#{@connection.site.display_name} answered. Numbers updated."
    when nil
      redirect_back_or_to settings_tracker_path(@connection.site), notice: "Your key changed while Sherlock was asking #{@connection.site.name}. Try again."
    else
      redirect_back_or_to settings_tracker_path(@connection.site), alert: @connection.error_message
    end
  rescue Engines::Withheld => error
    redirect_back_or_to settings_tracker_path(@connection.site), alert: error.message
  end
end
