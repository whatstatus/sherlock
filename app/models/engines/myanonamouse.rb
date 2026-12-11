# MyAnonamouse. A poll is one GET /jsonLoad.php?snatch_summary authenticated with the user's mam_id
# session cookie (Cookie: mam_id=<value>). MAM rotates the session cookie via Set-Cookie, so any new
# mam_id returned by a successful response is passed back in Stats#rotated_credential and saved by
# Connection so the session stays fresh across polls. Because the session cookie can act as the user
# on the site (including spending bonus points), MAM is a session_cookie site with a credential warning.
class Engines::Myanonamouse
  AUTH_ERROR = /not signed in|not logged in|invalid.*session|session.*expired|cookie/i
  RATE_LIMIT_ERROR = /rate\s*limit/i
  # The snatch_summary buckets each stat adds up. The user script reads the same answer in the member's
  # browser and gets these lists rendered into it (app/views/user_scripts/parsers/_myanonamouse.js.erb), so
  # it and this engine count the same way.
  # What the snapshot columns hold (uploaded and downloaded are bigint, the counts integer, bonus_points
  # numeric(16,2)). The user script gets these too. An answer beyond them is one Sherlock doesn't understand.
  MAX_BYTES = 2**63 - 1
  MAX_COUNT = 2**31 - 1
  # The largest bonus the column holds, in cents, after the bonus is rounded once to two places.
  MAX_BONUS_CENTS = 10**16 - 1
  SNATCH_BUCKETS = {
    seeding: %w[sSat seedUnsat seedHnr upAct],
    leeching: %w[leeching],
    snatched: %w[sSat seedUnsat seedHnr inactSat inactUnsat inactHnr],
    hit_and_runs: %w[seedHnr inactHnr],
    uploads: %w[upAct upInact]
  }.freeze

  def self.extract_mam_id(value)
    text = value.to_s.strip
    pair = text.match(/(?:\A|[;\s])mam_id=([^;\s]*)/i)
    return pair[1] if pair

    text.sub(/;\z/, "").strip
  end

  def initialize(site)
    @site = site
  end

  def fetch(credential, **)
    mam_id = self.class.extract_mam_id(credential)
    raise Engines::AccessDenied, "#{@site.name} needs your mam_id session cookie." if mam_id.blank?

    user, rotated_credential = request(mam_id)
    begin
      build_stats(user, rotated_credential)
    rescue KeyError, TypeError, ArgumentError, NoMethodError
      # The cookie was rotated even though the answer is unusable: hand it to the connection anyway.
      raise Engines::Error.new("#{@site.name} sent a response Sherlock doesn't understand.").tap { _1.rotated_credential = rotated_credential }
    end
  end

  private
    # The account's numbers, each checked before any is used: the id, the name, and every total and count
    # must be what they should be (whole numbers of 0 or more, never cut down from a fraction, never null),
    # or the whole answer is refused. The user script checks the same things.
    def build_stats(user, rotated_credential)
      uploaded = whole(user["uploaded_bytes"], MAX_BYTES)
      downloaded = whole(user["downloaded_bytes"], MAX_BYTES)
      external_user_id = whole(user["uid"]).to_s
      username = user["username"]
      raise ArgumentError, "username" unless username.is_a?(String) && username.strip.present?

      summary = user["snatch_summary"]
      raise ArgumentError, "snatch_summary" unless summary.nil? || summary.is_a?(Hash)
      counts = summary && counts_of(summary)

      Engines::Stats.new(
        external_user_id:,
        external_username: username.strip,
        uploaded:,
        downloaded:,
        ratio: ((BigDecimal(uploaded) / downloaded).round(4) if downloaded.positive?),
        bonus_points: bonus(user["seedbonus"]),
        seeding: sum_counts(counts, *SNATCH_BUCKETS[:seeding]),
        leeching: sum_counts(counts, *SNATCH_BUCKETS[:leeching]),
        snatched: sum_counts(counts, *SNATCH_BUCKETS[:snatched]),
        hit_and_runs: sum_counts(counts, *SNATCH_BUCKETS[:hit_and_runs]),
        uploads: sum_counts(counts, *SNATCH_BUCKETS[:uploads]),
        user_class: (user["classname"].strip.presence if user["classname"].is_a?(String)),
        required_ratio: nil, forum_posts: nil, torrent_comments: nil,
        rotated_credential:
      )
    end

    # Returns the parsed answer and the cookie the tracker rotated. Every error raised once an answer
    # arrived carries the rotated cookie too, since the old one may already be dead.
    def request(mam_id)
      response = Engines::Http.get(
        URI.join(@site.base_url, "/jsonLoad.php?snatch_summary"),
        "Cookie" => "mam_id=#{mam_id}",
        site: @site
      )
      rotated = rotated_cookie(response, mam_id)

      begin
        [ answer(response), rotated ]
      rescue Engines::Error => error
        error.rotated_credential ||= rotated
        raise
      end
    end

    def answer(response)
      case response.code.to_i
      when 200
        body = parse(response.body)
        return body if body.key?("uid")

        # What the tracker wrote is only used to tell the kind of error, never repeated: it is saved and
        # shown to the member, and could hold a cookie.
        error = (body["Error"] || body["error"]).to_s
        if error.present?
          if error.match?(RATE_LIMIT_ERROR)
            @site.rate_limited!(300)
            raise Engines::RateLimited, "#{@site.name} asked us to slow down."
          end
          raise Engines::AccessDenied, "#{@site.name} says you aren't signed in. Your session cookie may be wrong, expired, or locked to another IP." if error.match?(AUTH_ERROR)
          raise Engines::Error, "#{@site.name} answered with an error Sherlock doesn't understand."
        end

        raise Engines::Error, "#{@site.name} sent a response Sherlock doesn't understand."
      when 300..399
        raise Engines::AccessDenied, "#{@site.name} redirected the request. Your session cookie may be wrong, expired, or locked to another IP."
      when 401, 403
        raise Engines::AccessDenied, "#{@site.name} returned #{response.code}. Your session cookie may be wrong, expired, or locked to another IP."
      when 429
        # Engines::Http already paused the site for at least five minutes, or what Retry-After asked.
        raise Engines::RateLimited, "#{@site.name} asked us to slow down."
      else
        raise Engines::Error, "#{@site.name} returned HTTP #{response.code}."
      end
    end

    def rotated_cookie(response, current_mam_id)
      return unless response.respond_to?(:get_fields)

      cookies = Array(response.get_fields("set-cookie"))
      rotated = cookies.filter_map { |header| header[/(?:\A|;\s*)mam_id=([^;\s]+)/i, 1] }.last
      return if rotated.blank? || rotated.casecmp?("deleted") || rotated == current_mam_id

      rotated
    end

    def parse(body)
      JSON.parse(body).tap { raise JSON::ParserError unless _1.is_a?(Hash) }
    rescue JSON::ParserError
      raise Engines::Error, "#{@site.name} sent a response that isn't JSON."
    end

    # A whole number of 0 or more: an Integer, or a string of digits. Not a fraction, which Integer() would
    # cut down, and not nil, blank, true or text.
    def whole(value, max = nil)
      number = case value
      when Integer then value
      when String then value.match?(/\A\d+\z/) ? Integer(value, 10) : nil
      end
      number && !number.negative? && (max.nil? || number <= max) ? number : raise(ArgumentError, "not a whole number")
    end

    # The bonus points: a number of 0 or more, as an Integer, a Float or a string, rounded once to cents
    # (half up, as the column would) and then checked against what the column holds. The user script sends
    # the same cents, so the report endpoint's rounding to four places changes nothing.
    def bonus(value)
      return if value.nil?

      text = value.is_a?(Integer) || (value.is_a?(Float) && value.finite?) || value.is_a?(String) ? value.to_s : nil
      raise ArgumentError, "not a number" unless text&.match?(/\A\d+(\.\d+)?\z/)

      cents = BigDecimal(text).round(2, :half_up)
      cents * 100 <= MAX_BONUS_CENTS ? cents : raise(ArgumentError, "not a number")
    end

    # Each bucket's count that the answer has. A bucket that is there has to be an object, and its count
    # (when it has one) a whole number.
    def counts_of(summary)
      SNATCH_BUCKETS.values.flatten.uniq.filter_map do |bucket|
        entry = summary[bucket]
        next if entry.nil?
        raise ArgumentError, "bucket" unless entry.is_a?(Hash)

        [ bucket, whole(entry["count"], MAX_COUNT) ] unless entry["count"].nil?
      end.to_h
    end

    def sum_counts(counts, *keys)
      return unless counts

      values = counts.values_at(*keys).compact
      whole(values.sum, MAX_COUNT) if values.any?
    end
end
