class Snapshot < ApplicationRecord
  STATS = %i[uploaded downloaded buffer ratio bonus_points seeding leeching snatched hit_and_runs uploads forum_posts torrent_comments].freeze
  BYTE_STATS = %i[uploaded downloaded buffer].freeze

  belongs_to :connection

  # Where the numbers came from: an API Sherlock asked, or a user script in the member's browser, which
  # the member could have changed before it sent them (Connection.report!). tracker_history is history the
  # tracker showed the member, which the script imported for times Sherlock has no update from
  # (Connection#import_history!).
  enum :source, { api: "api", user_script: "user_script", tracker_history: "tracker_history" }, prefix: true

  scope :chronological, -> { order(:created_at) }

  # On a tracker with a required ratio, what the member can still download before falling below it.
  # Elsewhere, or with no required ratio (or 0) to count at, uploaded minus downloaded. Derived, never
  # stored.
  def self.buffer(uploaded, downloaded, required_ratio)
    required_ratio&.positive? ? (uploaded / required_ratio).floor - downloaded : uploaded - downloaded
  end

  def buffer
    required_ratio_rules&.buffer || self.class.buffer(uploaded, downloaded, counted_required_ratio)
  end

  # The required ratio the buffer counts at: this snapshot's, or while paranoia hides it, the last one
  # reported before. Where RequiredRatio knows the tracker's rules, the one the member will have once
  # the buffer is used up. nil on a tracker without one.
  def counted_required_ratio
    return unless connection.site.is_required_ratio_supported?

    @counted_required_ratio ||= required_ratio_rules&.counted_ratio || last_required_ratio
  end

  # nil unless RequiredRatio knows the tracker's rules.
  def required_ratio_rules
    return @required_ratio_rules if defined?(@required_ratio_rules)

    @required_ratio_rules = RequiredRatio.for(connection.site, uploaded:, downloaded:, required_ratio: last_required_ratio, seeding:, snatched:)
  end

  # Snapshots are only ever added. Rows go away through the ON DELETE CASCADE on connections.
  def readonly?
    persisted? || super
  end

  private
    def last_required_ratio
      connection.site.fixed_required_ratio || required_ratio || connection.required_ratio_at(created_at)
    end
end
