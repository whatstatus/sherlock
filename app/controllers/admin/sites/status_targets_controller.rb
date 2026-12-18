# Turns one of a site's status checks on or off, or saves its URL.
class Admin::Sites::StatusTargetsController < Admin::Sites::BaseController
  def update
    target = @site.status_targets.find_by!(kind: params[:kind])
    changes = params.expect(status_target: %i[url is_enabled])
    if target.update(changes)
      redirect_to settings_tracker_path(@site, anchor: "status-checks"), notice: notice_for(target, changes), status: :see_other
    else
      redirect_to settings_tracker_path(@site, anchor: "status-checks"), alert: "#{target.label}: URL #{target.errors[:url].to_sentence}.", status: :see_other
    end
  end

  private
    def notice_for(target, changes)
      if changes.key?(:is_enabled)
        target.is_enabled? ? "Checking #{@site.name}'s #{target.label} now." : "Stopped checking #{@site.name}'s #{target.label}. Its history stays."
      else
        "Saved the #{target.label} URL. Checks start over with it."
      end
    end
end
