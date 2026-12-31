# Anyone may read this, so only add fields, never rename or remove one, and document them in
# whatstatus/api.html.erb. Never a check's URL.
reasons = @history.ongoing.to_h { [ _1.status_target_id, _1.reason ] }

{
  trackers: @history.sites.map do |site, strips|
    {
      id: site.slug,
      name: site.name,
      checks: strips.select { _1.target.is_enabled? }.map do |strip|
        target = strip.target
        {
          kind: target.kind,
          state: target.state,
          state_since: target.state_since.iso8601,
          reason: reasons[target.id],
          checked_at: target.checked_at&.iso8601,
          uptime_90d: strip.uptime&.floor(2),
          days: strip.buckets.map do |day|
            {
              date: day.starts_at.to_date.iso8601,
              uptime: day.uptime&.floor(2),
              down_seconds: (day.down_seconds unless day.state == :none),
              reasons: day.reasons
            }
          end
        }
      end
    }
  end
}.to_json
