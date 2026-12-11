class Connection < ApplicationRecord
  FAILURES_BEFORE_FAILING = 3
  # "Update now" and "Test now" leave a tracker alone for this long after it was last asked.
  RECENT = 15.minutes
  # A user script sends once an hour. Sooner reports, like one from a second browser, are dropped.
  REPORT_INTERVAL = 50.minutes
  # A tracker the user script reads is overdue after this long without an update: the member may have
  # lost the script, or not browsed the tracker.
  REPORT_OVERDUE_AFTER = 3.days
  # PassThePopcorn's stats tab has about 250 points: hourly for a week, daily for a month, weekly for a year.
  HISTORY_LIMIT = 2_000

  belongs_to :user
  belongs_to :site
  has_many :snapshots
  has_many :cross_seed_snapshots

  encrypts :credential, :external_username, :external_user_id

  # needs_check: on an instance-key site, Sherlock stopped reading the member's profile until they click
  # Check, because their opt-in link is gone, the account is disabled, or the profile hides too much.
  enum :status, { ok: "ok", failing: "failing", needs_key: "needs_key", paused: "paused", needs_check: "needs_check" }
  # Whether the member wants the history their tracker shows them imported (import_history!). The script
  # asks while it's undecided.
  enum :history_import, { undecided: "undecided", wanted: "wanted", declined: "declined" }, prefix: :history

  validates :site_id, uniqueness: { scope: :user_id, message: "is already added" }
  validates :color, format: { with: /\A#[0-9a-f]{6}\z/, message: "must be a hex color like #1f7fa6" }, allow_nil: true
  before_validation { self.color = color.presence&.downcase }

  # Only trackers the user may still use (Site.available_to): taking back a grant stops its polls, and
  # so does a paused site. A connection also needs what its site reads with: the member's key, or on an
  # instance-key site the code of their opt-in link, or for the key's own account, the key. On a site whose
  # members use the user script, only an admin's own key is polled; the rest come in by themselves.
  scope :pollable, -> {
    where(status: %i[ok failing]).joins(:user, :site).merge(User.enabled).where(<<~SQL)
      (sites.availability = 'everyone' OR (sites.availability = 'granted' AND (users.is_admin OR EXISTS (
        SELECT 1 FROM site_grants WHERE site_grants.user_id = connections.user_id AND site_grants.site_id = connections.site_id))))
      AND (sites.pause_reason IS NULL OR sites.paused_until <= now())
      AND ((sites.key_owner IN ('member', 'user_script') AND connections.credential IS NOT NULL)
        OR (sites.key_owner = 'instance' AND (connections.profile_code IS NOT NULL OR connections.is_key_owner)))
    SQL
  }

  # Polled every hour and failing every time, so each poll costs the tracker a request for nothing.
  scope :still_failing, -> { pollable.failing }

  # The user's own order from Settings → Trackers. A new tracker goes to the end.
  scope :ordered, -> { joins(:site).order(:position, "sites.name") }
  before_create { self.position = user.connections.maximum(:position)&.next || 0 }

  # An open page of this user's morphs in new numbers whenever a poll finishes.
  broadcasts_refreshes_to ->(connection) { connection.user }

  # Saved only after the tracker accepted the key, together with the first snapshot.
  # stats: what the tracker answered for this key already, so it isn't asked twice (Admin::Sites::SetupsController).
  def self.connect!(user:, site:, api_key:, stats: nil)
    raise Engines::Error, "#{site.name} can't be added." unless site.available_to?(user) && site.key_allowed_for?(user)
    raise Engines::Error, "You already added #{site.name}." if user.connections.exists?(site:)
    raise Engines::Error, "Sherlock is full for #{site.name} right now." if site.full?

    stats ||= site.adapter.fetch(api_key)
    transaction do
      credential = api_key
      if site.session_cookie_credential?
        # MyAnonamouse: the admin may have switched the tracker to the user script, or turned it off, while
        # the request was out. The site's row lock holds that off until this connection is saved
        # (Site#use_user_script! takes it first for these trackers). The cookie the tracker rotated is kept.
        site.lock!
        raise Engines::Error, "#{site.name} can't be added." unless site.available_to?(user) && site.key_allowed_for?(user)

        credential = stats.rotated_credential || api_key
      end
      user.connections.create!(site:, credential:, external_user_id: stats.external_user_id,
        external_username: stats.external_username, polled_at: Time.current).tap do |connection|
        connection.snapshots.create!(stats.snapshot_attributes)
      end
    end
  end

  # A member's profile on an instance-key site, once Check found their opt-in link on it (ProfileClaim),
  # with the stats that Check read as the first snapshot. The site's row lock keeps one tracker account
  # on one Sherlock account, and the site within its capacity.
  def self.connect_profile!(user:, claim:)
    site = claim.site
    raise Engines::Error, "#{site.name} can't be added." unless site.available_to?(user) && site.instance_key?

    transaction do
      site.lock!
      raise Engines::Error, "You already added #{site.name}." if user.connections.exists?(site:)
      raise Engines::Error, "This #{site.name} account is already on Sherlock." if site.account_taken?(claim.external_user_id)
      raise Engines::Error, "Sherlock is full for #{site.name} right now." if site.full?

      user.connections.create!(site:, profile_code: claim.profile_code, external_user_id: claim.external_user_id,
        external_username: claim.external_username, polled_at: claim.checked_at).tap do |connection|
        connection.snapshots.create!(claim.stats.snapshot_attributes)
      end
    end
  end

  # The admin's own account on a site read with their key. The key reads it like a member's own key
  # would, with every stat, so it needs no opt-in link.
  def self.connect_key_owner!(user:, site:)
    raise Engines::Error, "#{site.name} can't be added." unless user.is_admin? && site.available_to?(user) && site.instance_key?
    raise Engines::Error, "You already added #{site.name}." if user.connections.exists?(site:)

    stats = site.adapter.fetch(site.instance_credential)
    transaction do
      site.lock!
      raise Engines::Error, "This #{site.name} account is already on Sherlock." if site.account_taken?(stats.external_user_id)

      user.connections.create!(site:, is_key_owner: true, external_user_id: stats.external_user_id,
        external_username: stats.external_username, polled_at: Time.current).tap do |connection|
        connection.snapshots.create!(stats.snapshot_attributes)
      end
    end
  end

  # Stats a member's user script read on the tracker in their own browser (UserScripts::ReportsController).
  # The first report adds the tracker. Returns whether it saved a snapshot: a report sooner than
  # REPORT_INTERVAL after the last one, or while updates are paused, is dropped.
  def self.report!(user:, site:, stats:)
    raise Engines::Error, "#{site.name} can't be added." unless site.available_to?(user) && site.reported_by?(user)
    raise Engines::Error, "Sherlock needs your uploaded and downloaded amounts." unless stats.trackable?

    if (connection = user.connections.find_by(site:))
      return connection.report!(stats)
    end

    transaction do
      site.lock!
      raise Engines::Error, "This #{site.name} account is already on Sherlock." if site.account_taken?(stats.external_user_id)

      connection = user.connections.create!(site:, external_user_id: stats.external_user_id,
        external_username: stats.external_username, polled_at: Time.current)
      connection.snapshots.create!(stats.snapshot_attributes.merge(source: :user_script))
      user.pending_connections.where(site:).delete_all
    end
    true
  end

  def report_overdue?
    reported? && !paused? && polled_at < REPORT_OVERDUE_AFTER.ago
  end

  def report!(stats)
    raise Engines::Error, "Sherlock reads #{site.name} with your key, not the user script." unless reported?
    raise Engines::Error, "That's another #{site.name} account than #{external_username}." if stats.external_user_id != external_user_id
    return false if paused? || polled_at > REPORT_INTERVAL.ago

    record(stats, source: :user_script)
    true
  end

  # History the tracker shows the member, like PassThePopcorn's stats tab, read by the user script: points
  # with a time in milliseconds, uploaded, downloaded and bonus points. Only points from before the first
  # update Sherlock collected are kept, so imported history never mixes with what Sherlock saw itself, and
  # importing again adds nothing it already has. Returns how many points were added.
  def import_history!(points, user_id:)
    raise Engines::Error, "Sherlock reads #{site.name} with your key, not the user script." unless reported?
    raise Engines::Error, "That's another #{site.name} account than #{external_username}." if user_id != external_user_id
    raise ArgumentError, "That's more history than Sherlock takes." if points.size > HISTORY_LIMIT

    collected_from = snapshots.where.not(source: :tracker_history).minimum(:created_at) || Time.current
    known = snapshots.source_tracker_history.pluck(:created_at).to_set(&:to_i)
    rows = points.filter_map do |point|
      at = Time.at(Integer(point[:at].to_s) / 1000).utc
      uploaded, downloaded = Integer(point[:uploaded].to_s), Integer(point[:downloaded].to_s)
      bonus_points = point[:bonus_points].nil? ? nil : BigDecimal(point[:bonus_points].to_s).round(2)
      raise ArgumentError, "History must be numbers of 0 or more." if [ uploaded, downloaded, bonus_points || 0 ].any?(&:negative?)
      next unless at.year >= 2000 && at < collected_from && known.add?(at.to_i)

      # The stats tab has no ratio, but it's exact from the totals.
      ratio = (BigDecimal(uploaded) / downloaded).round(4) if downloaded.positive?
      { uploaded:, downloaded:, ratio:, bonus_points:, source: "tracker_history",
        created_at: at, updated_at: at }
    end

    transaction do
      snapshots.insert_all!(rows) if rows.any?
      update!(history_import: :wanted, history_imported_at: Time.current)
    end
    rows.size
  rescue TypeError, FloatDomainError
    raise ArgumentError, "History must be numbers."
  end

  # Only the member does this, on Sherlock. The script never removes history.
  def remove_history!
    transaction do
      snapshots.source_tracker_history.delete_all
      update!(history_import: :declined, history_imported_at: nil)
    end
  end

  # Whether the script should send the tracker's history with its next report.
  def history_needed?
    history_wanted? && history_imported_at.nil? && is_history_available?
  end

  # When the instance key turns out to be this account's own (Site#use_instance_key!).
  def read_with_instance_key!
    update!(is_key_owner: true, credential: nil, profile_code: nil, error_message: nil, failure_count: 0,
      status: paused? ? :paused : :ok)
  end

  # Raises Engines::Withheld when Sherlock held back (the site is paused or busy, or the tracker asked it
  # to slow down). That isn't the connection's fault, so it changes nothing.
  def poll!
    return poll_session_cookie! if site.session_cookie_credential?

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    refuse_unless_available!
    record(fetch_stats)
    Rails.event.notify("poll.succeeded", site: site.slug, connection_id: id, duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
    true
  rescue Engines::Withheld
    raise
  rescue Engines::CheckNeeded => error
    failed(error, status: :needs_check, started:)
  rescue Engines::AccessDenied => error
    failed(error, status: :needs_key, started:)
  rescue Engines::Error => error
    failed(error, status: status_after_error, started:)
  end

  # Raises Engines::Error when the tracker refuses the new key, and leaves the old one in place. The key
  # must belong to the same tracker account, so the history stays one account's.
  def replace_key!(api_key)
    refuse_unless_available!
    raise Engines::Error, "#{site.name} reads your profile on this Sherlock, not a key." if site.instance_key?
    raise Engines::Error, "#{site.name} gets your stats from the user script on this Sherlock, not a key." unless site.key_allowed_for?(user)

    stats = site.adapter.fetch(api_key)
    if stats.external_user_id != external_user_id
      raise Engines::Error, "That key belongs to another #{site.name} account. Use a key from #{external_username}."
    end
    return replace_session_cookie!(stats, api_key) if site.session_cookie_credential?

    transaction do
      self.credential = api_key
      self.status = :ok
      record(stats)
    end
  end

  # ids in the order the user dragged them into. Ids that aren't the user's are ignored, and trackers
  # left out keep their place after the ones given.
  def self.reorder!(user, ids)
    connections = user.connections.ordered.to_a
    ordered = ids.filter_map { |id| connections.find { _1.id == id.to_i } }.uniq
    transaction do
      (ordered + (connections - ordered)).each_with_index { |connection, position| connection.update_column(:position, position) }
    end
  end

  def pause!
    update!(status: :paused)
  end

  def resume!
    update!(status: :ok, failure_count: 0, error_message: nil) if paused?
  end

  # Whether an admin can stop this connection's failing updates: only ones the member can start again,
  # with a new key or Check again.
  def stoppable?
    failing? && (profile? || credential.present?)
  end

  # An admin stops updates that keep failing, so they stop costing the tracker requests. The connection
  # then waits on the member like a refused key or a missing link, with the reason on their dashboard.
  def stop!
    raise Engines::Error, "#{site.name} isn't failing for #{user.username} anymore." unless stoppable?

    restart = profile? ? "click Check again" : "enter your #{site.key_name} again"
    update!(status: profile? ? :needs_check : :needs_key,
      error_message: "Stopped after #{failure_count} failed updates. Last error: #{error_message.to_s.truncate(350).presence || "none saved."} Fix it, then #{restart} to start updating.")
  end

  def latest_snapshot
    @latest_snapshot ||= snapshots.order(created_at: :desc).first
  end

  # The last required ratio reported by then, so it still counts while paranoia hides it. nil on a
  # tracker without one, or when none was ever reported.
  def required_ratio_at(time)
    return unless site.is_required_ratio_supported?

    snapshots.where(created_at: ..time).where.not(required_ratio: nil).order(created_at: :desc).pick(:required_ratio)
  end

  def history(range)
    History.new(self, range:)
  end

  def change(since:)
    History.change(self, since:)
  end

  def next_poll_at
    user.next_poll_at if (ok? || failing?) && !reported?
  end

  # Whether "Update now" may ask the tracker. Profiles read with the admin's key wait for the hourly poll,
  # except for admins. Sherlock never asks a tracker a user script reads.
  def updatable_now?
    !reported? && (site.member_key? || user.is_admin?)
  end

  # Whether the user script sends this tracker's stats, rather than Sherlock asking for them.
  def reported?
    site.user_script_key? && credential.nil?
  end

  # "Update now" and "Test now" skip a tracker asked this recently.
  def recently_polled?
    polled_at.present? && polled_at > RECENT.ago
  end

  def profile?
    profile_code.present?
  end

  # The color the charts draw this tracker with: the user's pick, or the site default until they do.
  def display_color
    color || site.default_color
  end

  private
    def refuse_unless_available!
      raise Engines::Error, "#{site.display_name} isn't available to you on this Sherlock." unless site.available_to?(user)
    end

    def fetch_stats
      if site.instance_key? && is_key_owner?
        begin
          site.adapter.fetch(site.instance_credential, external_user_id:)
        rescue Engines::AccessDenied
          site.pause!(:key_refused)
          raise Engines::Paused, "#{site.name} refused the admin's key. Sherlock reads nobody there until the admin saves one that works."
        end
      elsif site.instance_key?
        site.adapter.fetch_profile(external_user_id, profile_code).tap do |stats|
          raise Engines::CheckNeeded, "Your #{site.name} profile hides your uploaded or downloaded amount, so Sherlock has nothing to chart." unless stats.trackable?
        end
      else
        raise Engines::AccessDenied, "Sherlock has no key for #{site.name}. Add one to keep tracking." if credential.nil?

        site.adapter.fetch(credential, external_user_id:)
      end
    end

    def record(stats, source: :api)
      transaction do
        snapshots.create!(stats.snapshot_attributes.merge(source:))
        update!(status: status_after_success, polled_at: Time.current, error_message: nil, failure_count: 0,
          external_username: stats.external_username)
      end
      @latest_snapshot = nil
    end

    # replace_key! for a tracker whose session cookie rotates with its answers (MyAnonamouse). The cookie the
    # tracker rotated is the credential to keep, and it's saved before the snapshot, so a failing snapshot
    # can't lose it. The tracker's mode and availability are read again under the site's lock and then this
    # connection's, the order Site#use_user_script! and Site#use_member_keys! use for these trackers, since
    # the admin may have changed them while the request was out. A newer key saved before the snapshot drops
    # this answer.
    def replace_session_cookie!(stats, api_key)
      saved = stats.rotated_credential || api_key
      transaction do
        site.lock!
        lock!
        check_replaceable!
        update!(credential: saved)
      end
      with_lock do
        next if credential != saved

        self.status = :ok
        record(stats)
      end
    end

    # What replace_key! checks before asking the tracker, for replace_session_cookie! to check again.
    def check_replaceable!
      refuse_unless_available!
      raise Engines::Error, "#{site.name} reads your profile on this Sherlock, not a key." if site.instance_key?
      raise Engines::Error, "#{site.name} gets your stats from the user script on this Sherlock, not a key." unless site.key_allowed_for?(user)
    end

    # poll! for a tracker whose session cookie rotates with its answers (MyAnonamouse), and nothing else.
    # The new cookie is saved on its own, before the snapshot and even when the answer is unusable, or the
    # old one would be dead on the next poll. Under the row lock, a poll that started with a credential
    # replaced since (replace_key!) changes nothing: what the old one answered says nothing about the new
    # one. Returns nil then, true when the answer was recorded and false when the poll failed. A poll
    # queued before the admin switched the tracker to the user script finds the connection reported by the
    # script and does nothing, so it can't overwrite the switch's message or delay the first report.
    def poll_session_cookie!
      return if reported?

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      used = credential
      refuse_unless_available!
      stats = fetch_stats
      used = stored_rotation(used, stats.rotated_credential)
      recorded = with_lock do
        next false unless credential == used

        record(stats)
        true
      end
      return unless recorded

      Rails.event.notify("poll.succeeded", site: site.slug, connection_id: id, duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
      true
    rescue Engines::Withheld => error
      keep_rotation(used, error.rotated_credential)
      raise
    rescue Engines::Error => error
      used = stored_rotation(used, error.rotated_credential)
      with_lock do
        next unless credential == used

        status = case error
        when Engines::CheckNeeded then :needs_check
        when Engines::AccessDenied then :needs_key
        else status_after_error
        end
        failed(error, status:, started:)
      end
    end

    # Saves the cookie only if the stored credential is still the one the request used. Answers whether it did.
    def keep_rotation(used, rotated)
      return false if rotated.blank? || used.nil?

      with_lock do
        next false unless credential == used

        update!(credential: rotated)
        true
      end
    end

    # The credential this poll counts as its own: the rotated one once it's stored.
    def stored_rotation(used, rotated)
      keep_rotation(used, rotated) ? rotated : used
    end

    def failed(error, status:, started:)
      update!(status:, polled_at: Time.current, error_message: error.message.truncate(500), failure_count: failure_count + 1)
      Rails.event.notify("poll.failed", site: site.slug, connection_id: id, error: error.class.name, status:,
        duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
      false
    end

    def status_after_success
      paused? ? :paused : :ok
    end

    # A passing error doesn't undo a status that waits for the member, like needs_key or needs_check.
    def status_after_error
      return status unless ok? || failing?

      failure_count + 1 >= FAILURES_BEFORE_FAILING ? :failing : :ok
    end
end
