class Site < ApplicationRecord
  enum :engine, { gazelle: "gazelle", hdbits: "hdbits", btn: "btn", gazellegames: "gazellegames", unit3d: "unit3d",
                  anthelion: "anthelion", animebytes: "animebytes", user_script: "user_script" }
  enum :credential_kind, { api_key: "api_key", passkey: "passkey" }, suffix: :credential
  enum :tier, { supported: "supported", beta: "beta", unsupported: "unsupported" }
  # Who may add and poll the tracker: everyone, only admins and the people granted it in /admin, or
  # nobody. Trackers with a credential_warning start as granted.
  enum :availability, { everyone: "everyone", granted: "granted", off: "off" }
  # Whose key reads the tracker: each member's own, the admin's for everyone, which reads the profiles of
  # members who opted in (see Engines::Gazelle#fetch_profile), or nobody's: members' user scripts send
  # their stats (Connection.report!), and only admins may still add their own key where there's an API.
  enum :key_owner, { member: "member", instance: "instance", user_script: "user_script" }, suffix: :key
  enum :pause_reason, { rate_limited: "rate_limited", key_refused: "key_refused", errors: "errors", admin: "admin" }, prefix: :paused_for

  has_many :connections
  has_many :site_grants
  has_many :status_targets

  # How members other than the admin track a tracker, the second question in its setup
  # (Admin::Sites::SetupsController), by key_owner: their own key, an opt-in link on their profile that the
  # admin's key reads, or the user script. Who may is availability, the first.
  MEMBER_METHODS = { "member" => "own keys", "instance" => "opt-in link", "user_script" => "user script" }.freeze

  encrypts :instance_credential

  # Tracker errors (5xx, timeouts) in a row, across all members, before the site pauses for an hour. Each
  # further one doubles the pause, up to a day.
  FAILURES_BEFORE_PAUSE = 5
  PAUSE_MESSAGES = {
    "rate_limited" => "%{name} asked Sherlock to slow down",
    "key_refused" => "%{name} refused the admin's key",
    "errors" => "%{name} kept failing",
    "admin" => "the admin paused it"
  }.freeze

  # The trackers a user may add, and whose connections keep polling. Connection.pollable says the
  # same in SQL for all users at once.
  scope :available_to, ->(user) {
    sites = where.not(availability: :off).where.not(tier: :unsupported).order(:name)
    user.is_admin? ? sites : sites.everyone.or(sites.where(id: user.site_grants.select(:site_id)))
  }

  # Trackers anyone may join through with an open invite: read with the instance key and open to everyone.
  scope :joinable, -> { instance_key.everyone.where.not(tier: :unsupported).order(:name) }

  # UNIT3D trackers that hold every member to one minimum ratio their API doesn't report. The buffer
  # counts at it, as the tracker's own does. Read when the buffer is worked out, so stored snapshots
  # follow it too. From the "global MR" note in each tracker's definition in Jackett and Prowlarr.
  FIXED_REQUIRED_RATIOS = { "aither" => 0.4r, "blutopia" => 0.4r, "luminarr" => 0.6r, "onlyencodes" => 0.4r }.freeze

  def fixed_required_ratio
    FIXED_REQUIRED_RATIOS[slug] if is_required_ratio_supported?
  end

  def to_param
    slug
  end

  # What the UI calls the tracker: its name, or its short code (BTN, HDB) for people who chose short
  # names in their preferences. Messages saved for later, exports and imports use the name.
  def display_name
    Current.user&.is_tracker_name_short? ? short_name : name
  end

  # What the tracker's key is called: HDBits has a passkey.
  def key_name
    passkey_credential? ? "passkey" : "API key"
  end

  # Whether members can track it this way (a key_owner): with their own key where it has an API, an
  # opt-in link where the admin's key reads profiles, and the user script where it has a parser.
  def key_owner_possible?(owner)
    case owner.to_s
    when "member" then !user_script?
    when "instance" then opt_in_possible?
    when "user_script" then is_user_script_supported?
    else false
    end
  end

  # Why not, for the setup.
  def key_owner_impossible_reason(owner)
    case owner.to_s
    when "member" then "#{name} has no API Sherlock can read stats with."
    when "instance" then "#{name}'s API can't read another member's profile."
    when "user_script" then "The user script can't read #{name} yet."
    end
  end

  # Whether members can opt in here: Sherlock reads their profiles with the admin's key.
  def opt_in_possible?
    instance_key_possible? && privacy_settings_url.present?
  end

  def available_to?(user)
    Site.available_to(user).exists?(id)
  end

  # Whether this user adds the tracker with a key, rather than the user script. Admins keep their own key
  # where the tracker has an API, since a key on their own server is theirs to give.
  def key_allowed_for?(user)
    member_key? || (user_script_key? && !user_script? && user.is_admin?)
  end

  # Whether this user's stats come from the user script.
  def reported_by?(user)
    user_script_key? && !key_allowed_for?(user)
  end

  # Trackers whose user script parser also reads the history the tracker shows its members (the parser's
  # history()), which members can import (Connection#import_history!).
  USER_SCRIPT_HISTORY = %w[passthepopcorn].freeze

  def user_script_history?
    USER_SCRIPT_HISTORY.include?(slug)
  end

  # Trackers where the user script can show the member's buffer on the tracker's own pages, once they turn
  # that on in their browser (user_scripts/parsers/_redacted_buffer). It sends nothing from there.
  USER_SCRIPT_BUFFER = %w[redacted].freeze

  def self.user_script_buffer
    where(slug: USER_SCRIPT_BUFFER)
  end

  def self.user_script_buffer_for(user)
    user_script_buffer.where(id: user.connections.select(:site_id))
  end

  # The trackers the user script reports for this user. The script sends nothing from any other.
  def self.reported_by(user)
    available_to(user).where(is_user_script_supported: true).select { _1.reported_by?(user) }
  end

  # Members send their stats with the user script, and their keys are deleted, as when the tracker is
  # turned off: the admin chose this because members shouldn't hand Sherlock their keys. Members read with
  # the admin's key lose their opt-in link too. `keep` is the admin setting it up when their key stays,
  # or nil when their own stats come from the script too. Everyone else is asked to install the script.
  def use_user_script!(keep:)
    raise Engines::Error, "#{name} has no user script." unless is_user_script_supported?

    transaction do
      switched = connections.where.not(credential: nil).or(connections.where.not(profile_code: nil)).or(connections.where(is_key_owner: true))
      switched = switched.where.not(user: keep) if keep
      switched.update_all(credential: nil, profile_code: nil, is_key_owner: false, status: "needs_check",
        error_message: "#{name} now gets your stats from the user script in your browser. Install it to keep tracking.")
      # The admin's own account read with the instance key keeps going with their key, given again.
      connections.where(user: keep, is_key_owner: true).update_all(is_key_owner: false) if keep
      update!(key_owner: :user_script, instance_credential: nil)
    end
  end

  # Whether this tracker's engine can read another member's profile with the admin's key.
  def instance_key_possible?
    adapter.respond_to?(:fetch_profile)
  end

  # The stats a profile on this tracker can show, beyond the ones it must (Engines::PROFILE_NEEDED).
  def profile_stats
    adapter.class::PROFILE_STATS
  end

  # Hands out this site's next request slot and returns how many seconds to wait for it. One UPDATE does
  # it for every process at once, and nothing is locked while the caller waits. Raises Engines::Paused
  # while the site is paused, and Engines::Busy if the slot is further away than `within` seconds.
  # A status check goes out through a pause for tracker errors: those say the site may be down, which is
  # what the check is there to find out. It still waits for its slot.
  def reserve_request!(within:, for_key_test: false, status_check: false)
    # uncached: select_value would otherwise answer a repeat of the same UPDATE from the query cache,
    # which jobs and requests turn on, without running it.
    wait = self.class.uncached { self.class.connection.select_value(self.class.sanitize_sql([ <<~SQL, id:, within:, for_key_test:, status_check: ])) }
      UPDATE sites s
      SET next_request_at = GREATEST(s.next_request_at, clock_timestamp()) + s.request_interval
      WHERE s.id = :id
        AND (s.pause_reason IS NULL OR s.paused_until <= clock_timestamp()
          OR (:for_key_test AND s.pause_reason = 'key_refused') OR (:status_check AND s.pause_reason = 'errors'))
        AND s.next_request_at <= clock_timestamp() + make_interval(secs => :within)
      RETURNING EXTRACT(EPOCH FROM s.next_request_at - s.request_interval - clock_timestamp())
    SQL
    return [ wait.to_f, 0 ].max if wait

    reload
    if paused? && !(for_key_test && paused_for_key_refused?) && !(status_check && paused_for_errors?)
      raise Engines::Paused, "Sherlock paused #{name}: #{pause_message}."
    end

    raise Engines::Busy, "#{name} is busy right now. Try again in a minute."
  end

  # Called with every answer from the tracker. A 429 pauses the site, a 5xx counts towards pausing it,
  # anything else shows the tracker is up. Of a status check's answers only a 429 counts: a site being
  # down is no reason to stop checking whether it's down.
  def tracker_answered(response, status_check: false)
    case response.code.to_i
    when 429 then rate_limited!(Integer(response["Retry-After"].to_s, exception: false))
    when 500.. then tracker_failed unless status_check
    else tracker_up unless status_check
    end
  end

  def rate_limited!(retry_after)
    pause!(:rate_limited, retry_after.to_i.clamp(5.minutes.to_i, 24.hours.to_i).seconds)
  end

  # A 5xx or a timeout.
  def tracker_failed
    streak = self.class.uncached { self.class.connection.select_value("UPDATE sites SET failure_streak = failure_streak + 1 WHERE id = #{id.to_i} RETURNING failure_streak") }
    pause!(:errors, [ 2**(streak - FAILURES_BEFORE_PAUSE), 24 ].min.hours) if streak >= FAILURES_BEFORE_PAUSE
  end

  # Ends a streak of errors, and a timed pause that's over. A pause that's still running stays: the
  # answer may have been on its way when the site paused.
  def tracker_up
    self.class.where(id:).where("failure_streak > 0 OR paused_until <= clock_timestamp()")
      .update_all(failure_streak: 0, pause_reason: nil, paused_until: nil)
  end

  # Without a duration, the pause lasts until someone acts: the admin resumes, or saves a key that works.
  # A timed pause doesn't cut one of those short.
  def pause!(reason, duration = nil)
    sites = self.class.where(id:)
    sites = sites.where(pause_reason: nil).or(sites.where(pause_reason: %w[rate_limited errors])) if duration
    sites.update_all(pause_reason: reason.to_s, paused_until: duration&.from_now)
    reload
  end

  # A website or tracker check works again after an outage. Unless another check still sees the site
  # down, a pause for errors ends here, so polls start again at the next update instead of waiting out
  # a pause that may have grown to a day. Other pauses stay.
  def outage_over!
    return if StatusIncident.down_since(id).any?

    self.class.where(id:, pause_reason: "errors").update_all(pause_reason: nil, paused_until: nil, failure_streak: 0)
  end

  def resume!
    update!(pause_reason: nil, paused_until: nil, failure_streak: 0)
  end

  def paused?(now = Time.current)
    pause_reason.present? && (paused_until.nil? || paused_until > now)
  end

  def pause_message
    format(PAUSE_MESSAGES.fetch(pause_reason), name:)
  end

  # How many members this site can take: half of an hour's request slots, so Checks, tests and a slow
  # hour still fit.
  def capacity
    1.hour.to_i / request_interval.to_i / 2 / requests_per_poll
  end

  def full?
    connections.count >= capacity
  end

  # Whether a tracker account is on this Sherlock already. external_user_id is encrypted without
  # deterministic mode, so this reads the site's connections; a few hundred at most (see capacity).
  def account_taken?(external_user_id)
    Connection.where(site: self).find_each.any? { _1.external_user_id == external_user_id.to_s }
  end

  # Starts reading members' profiles with the admin's key, once the tracker accepted it for the admin's
  # own profile. Members who connected with their own key keep their history: their keys are deleted
  # and they're asked to add their opt-in link instead. The key's own account reads with the key and
  # needs no link (Connection#is_key_owner); a different key hands that over to its account. Saving a
  # working key also ends a key_refused pause.
  def use_instance_key!(api_key)
    raise Engines::Error, "#{name} can't read members' profiles." unless opt_in_possible?
    raise Engines::Error, "Add a contact for tracker staff in Admin → Settings first, so #{name}'s staff can reach you." if InstanceSetting.tracker_contact.blank?

    key = api_key.to_s.strip.presence || instance_credential
    raise Engines::Error, "Enter your #{name} API key." if key.blank?

    owner_id = Current.set(tracker_purpose: "instance_key") { adapter.check_instance_key(key) }
    transaction do
      if member_key? || instance_credential != key
        self.class.connection.exec_update(self.class.sanitize_sql([ <<~SQL, id:, member_key: !instance_key?, message: "#{name} now reads your profile instead of your key. Add your Sherlock link to it to keep tracking." ]))
          UPDATE connections
          SET credential = NULL, is_key_owner = false, profile_code = substr(md5(random()::text || id::text), 1, 10),
              status = 'needs_check', error_message = :message, failure_count = 0
          WHERE site_id = :id AND (:member_key OR is_key_owner)
        SQL
      end
      update!(key_owner: :instance, instance_credential: key, **(paused_for_key_refused? ? { pause_reason: nil, paused_until: nil } : {}))
      connections.find_each.find { _1.external_user_id == owner_id }&.read_with_instance_key!
    end
  end

  # Back to each member's own key. The admin's key is deleted, and members are asked for theirs. Keys
  # admins kept on a user-script site stay.
  def use_member_keys!
    transaction do
      connections.where(credential: nil).update_all(profile_code: nil, is_key_owner: false, status: "needs_key",
        error_message: "#{name} now needs your own API key. Add it to keep tracking.")
      update!(key_owner: :member, instance_credential: nil, **(paused_for_key_refused? ? { pause_reason: nil, paused_until: nil } : {}))
    end
  end

  # Turning a site off deletes the keys members gave for it: Sherlock only keeps keys for trackers it
  # may use. History stays, and turning the site on again asks for a new key.
  def update_availability!(availability)
    transaction do
      update!(availability:)
      if off?
        connections.where.not(credential: nil).update_all(credential: nil, status: "needs_key",
          error_message: "#{name} is off on this Sherlock, so your key was deleted. Your history is kept. To keep tracking, run your own Sherlock and import your history there.")
      end
    end
  end

  # Whether a torrent announcing to this host belongs to this tracker. Subdomains count, so
  # "gazellegames.net" also covers "tracker.gazellegames.net". Without tracker_hosts, the tracker
  # announces on its website's host, as UNIT3D trackers do.
  def tracker_host?(host)
    (tracker_hosts.presence || [ base_url && self.host ].compact).any? { host == _1 || host.end_with?(".#{_1}") }
  end

  def adapter
    Engines.for(self)
  end

  # Sites whose API needs the username next to the key (HDBits, Anthelion), or doesn't report it
  # (AnimeBytes).
  def needs_username?
    hdbits? || anthelion? || animebytes?
  end

  # What a connection stores from the key form: the bare key, or with a username, both as JSON.
  def credential_from(params)
    key = params[:api_key].to_s.strip
    return key unless needs_username?

    { :username => params[:username].to_s.strip, (hdbits? ? :passkey : :api_key) => key }.to_json
  end

  def host
    URI(base_url).host
  end

  # A member-key Gazelle poll asks three things (index, community_stats, user); everything else one.
  def requests_per_poll
    member_key? && gazelle? ? 3 : 1
  end

  # Short code shown in place of a favicon. Loading the tracker's own icon would make every
  # visitor's browser contact the tracker.
  def monogram
    name.scan(/[A-Z0-9]/).first(2).join.presence || name.first(2).upcase
  end

  # The chart color a tracker starts with, taken from its icon and softened, but never red or green,
  # which mean down and up elsewhere in Sherlock. Black-and-white icons get a grey of their own. A
  # tracker without an entry keeps whatever its slug hashes to in the fallback palette.
  def default_color
    DEFAULT_COLORS.fetch(slug) { FALLBACK_COLORS[slug.sum % FALLBACK_COLORS.size] }
  end

  DEFAULT_COLORS = {
    "redacted" => "#8e90c8", # the headphones
    "orpheus" => "#a2a8b0", # silver
    "hdbits" => "#6f8799",
    "broadcasthenet" => "#2a9bc9",
    "gazellegames" => "#49718e",
    "phoenixproject" => "#f0844f",
    "anthelion" => "#5faed9",
    "animebytes" => "#e0699b",
    "aither" => "#8b8d93",
    "blutopia" => "#2f86d6",
    "darkpeers" => "#5e6168",
    "homiehelpdesk" => "#2ba3a8",
    "itatorrents" => "#8a8f8b",
    "lst" => "#a5a5a5",
    "luminarr" => "#7891d1",
    "oldtoons" => "#e39aa3",
    "onlyencodes" => "#f2a23a",
    "racing4everyone" => "#b86b75",
    "rastastugan" => "#7c7f88",
    "reelflix" => "#a35865",
    "seedpool" => "#7fbde3",
    "uploadcx" => "#737680",
    "yuscene" => "#3cc4cc"
  }.freeze

  FALLBACK_COLORS = [ "#5b8fc9", "#3f9c9a", "#d08c4a", "#8f7fc4", "#b8a046", "#7890a8" ].freeze
end
