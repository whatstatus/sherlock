# Sherlock

Sherlock tracks your stats on private trackers over time: upload, download, ratio, bonus points and
more. Every hour it reads your stats and draws the history. It uses your own API key where the
tracker allows that. Where it doesn't, the admin's key reads your profile on the tracker once you opt
in, so Sherlock sees only what your paranoia settings show other members. Where a tracker has no API
Sherlock can use, a user script in your browser reads your own pages and sends your stats.

![Dashboard](docs/screenshots/dashboard.png)

| One tracker | Dark theme |
|---|---|
| ![Tracker page](docs/screenshots/tracker.png) | ![Dashboard in the dark theme](docs/screenshots/dashboard-dark.png) |

These screenshots use made-up demo data.

## Features

- A dashboard with all your trackers, and a history page for each one.
- Charts for upload, download, ratio and bonus points, plus a comparison across trackers.
- Supports Redacted, Orpheus, BroadcasTheNet, GazelleGames and HDBits. In beta: PhoenixProject,
  Anthelion, AnimeBytes, PassThePopcorn, and UNIT3D trackers such as Aither, Blutopia, Seedpool and
  ULCX. To ask for another, see [Requesting a tracker](#requesting-a-tracker).
- A status page with the website, tracker and IRC checks of each tracker, and alerts on your phone
  through Pushover or ntfy when one goes down or comes back up. Charts shade the outages of your
  own trackers. Some of the hosted version's checks are public at
  [whatstatus.info](https://whatstatus.info), also as a [JSON API](https://whatstatus.info/api).
- A leaderboard for each tracker, ranked by net upload, among the members connected to that tracker.
  You only show up on it if you opt in.
- Share cards: an image of the buffer you gained, to post on a tracker.
- It can read your torrents from [qui](https://getqui.com) and show
  how many of them are cross-seeded: seeding the same files on more than one tracker.
- API keys are encrypted in the database and never shown again after you save them.
- Prometheus metrics: every user can scrape their own stats from `/users/metrics` with a token from
  Settings → Developer.
- Optional [TRMNL](#trmnl) plugin that shows your trackers on an e-ink display.
- Export and import your data, so it's easy to move between the hosted version and your own server,
  in either direction.
- Invite only. Users can invite others, and admins see the invite tree at `/admin`.
- Light and dark theme.

## TRMNL

Sherlock can show your trackers on a [TRMNL](https://trmnl.com) e-ink display. It is optional and off until
you create a token in Settings → Developer. Then [install the
plugin](https://trmnl.com/recipes/sherlock-585322) and enter the token. It also works with your own server, if
TRMNL can reach it from the internet. The source is in [`integrations/trmnl`](integrations/trmnl).

<details>
<summary>Photo of Sherlock on a TRMNL X</summary>

![Sherlock on a TRMNL X, with the tracker names blurred](docs/screenshots/trmnl.jpg)

</details>

## Run it yourself with Docker

Every release publishes an image to `ghcr.io/whatstatus/sherlock` for amd64 and arm64, so it also
runs on a Raspberry Pi or an Apple Silicon Mac. You need Docker with Compose. Sherlock expects a reverse proxy in front that serves it over HTTPS (Caddy, Traefik, nginx). To run it over
plain HTTP on a private network, set `FORCE_SSL=false`.

**1. Create your secrets.** This writes `credentials/production.yml.enc`, its key
`credentials/production.key` and the database password `credentials/db-password`. Back up the
`credentials` folder: without the key, the saved API keys can't be decrypted.

```sh
mkdir credentials
docker run --rm --user "$(id -u):$(id -g)" -e APP_HOST=setup \
  -v "$PWD/credentials:/rails/config/credentials" ghcr.io/whatstatus/sherlock sh -c '
  { echo "secret_key_base: $(bin/rails secret)"; bin/rails db:encryption:init | tail -n 4; } > /tmp/credentials.yml
  EDITOR="cp /tmp/credentials.yml" bin/rails credentials:edit --environment production'
(umask 077; openssl rand -hex 32 > credentials/db-password)
```

Sherlock runs as uid 1000 in the container and reads the key and the password from these files. If
`id -u` doesn't print `1000`, hand the files to that user, and use `sudo` to read them from then on:

```sh
sudo chown -R 1000:1000 credentials
```

**2. Create a `.env` file** next to it:

```sh
APP_HOST=sherlock.example.com
```

**3. Create `compose.yml`.** Sherlock runs in one container, which serves the site and polls the
trackers. Leave out the `db` service if you already run Postgres 18, and set `DB_HOST` to it.

```yaml
services:
  db:
    image: postgres:18
    restart: unless-stopped
    environment:
      POSTGRES_DB: sherlockdb_prod
      POSTGRES_USER: sherlockdb_prod_write
      POSTGRES_PASSWORD_FILE: /run/secrets/db_password
    secrets: [db_password]
    volumes:
      - db:/var/lib/postgresql
    healthcheck:
      test: pg_isready -U sherlockdb_prod_write -d sherlockdb_prod
      interval: 5s

  sherlock:
    image: ghcr.io/whatstatus/sherlock:latest
    restart: unless-stopped
    depends_on:
      db: { condition: service_healthy }
    ports: ["3000:3000"]
    env_file: .env
    environment:
      DB_HOST: db
      DB_PASSWORD_FILE: /run/secrets/db_password
      SOLID_QUEUE_IN_PUMA: "true"
    secrets: [db_password]
    volumes:
      - ./credentials:/rails/config/credentials:ro
    healthcheck:
      test: curl -fs http://localhost:3000/up
      interval: 5s
      start_period: 60s

secrets:
  db_password:
    file: ./credentials/db-password

volumes:
  db:
```

Without Compose, against a Postgres you already have, with its password in `credentials/db-password`:

```sh
docker run -d --name sherlock --restart unless-stopped -p 3000:3000 --env-file .env \
  -e DB_HOST=your-postgres-host -e SOLID_QUEUE_IN_PUMA=true \
  -e DB_PASSWORD_FILE=/rails/config/credentials/db-password \
  -v "$PWD/credentials:/rails/config/credentials:ro" ghcr.io/whatstatus/sherlock:latest
```

**4. Start it** with `docker compose up -d`, point your proxy at port 3000 and open
`https://$APP_HOST/` (or `http://$APP_HOST:3000/` with `FORCE_SSL=false`). The first account you
create becomes the admin. After that, people join with invites.

The container updates the database and the tracker list every time it starts, and polls the
trackers every hour.

### Who can use what

Every tracker starts off. The admin turns on the first one in the setup on their dashboard, and picks
who can use each tracker in Admin → Trackers. Each tracker has one settings page: a member's own account
on it, and below that, for admins only, this Sherlock's settings for it:

- **Everyone.** Anyone on this Sherlock can add it.
- **Granted only.** Admins, and the people you turn the tracker on for on their page in Admin →
  Invite tree. A tracker you set up for only yourself starts out this way. HDBits only gives out the passkey from your
  torrents, and anyone holding it can download as you, so people should only add it to a Sherlock
  whose admin they trust.
- **Off.** Nobody can add it, it stops updating, and the keys members saved for it are deleted. Their
  history stays.

Taking a tracker away from someone stops it updating for them, but keeps their key and history.

**Running Sherlock for other people?** Check each tracker's rules first. Many don't allow members to
give their API key to someone else's service. Use your key for everyone where the tracker allows that,
or set the tracker to Granted only. You're responsible for what your instance asks members to share.

### Instance keys

The admin sets up a tracker from Admin → Trackers or Add tracker with their own key, as on any Sherlock, and ticks whether
people they invite can track their stats there too. On trackers whose API can read other members'
profiles (Redacted, Orpheus, PhoenixProject and GazelleGames) that uses the admin's key for everyone. Sherlock then reads each member's profile with that key, as other
members of the tracker see it. A member opts in by putting a Sherlock link on their profile; Sherlock
checks for it on every read and stops when it's gone. Paranoia applies, and bonus points aren't on
profiles. The key needs the User permission to read profiles, and Sherlock only sends it GET requests.
Switching deletes the members' own keys for that site; their history stays. The admin's own account
needs no link: their key reads it directly, with every stat.

Admins can also make open invites, for more than one person or without an end. They only let in
members of such a tracker: before joining, people put their opt-in link on their profile there, and
Sherlock checks it. So an open invite is safe to post in that tracker's forum.

Every tracker request carries the contact you set in Admin → Settings (an email address, your tracker
username or an IRC channel), so staff can reach you. Sherlock
sends each tracker at most one request per interval (2 seconds by default, set per site) from all
processes together, and pauses a site on its own when it answers 429 or keeps failing.

### User script

Sherlock has one user script, which does two separate things. Members can use either or both.

**Send stats to Sherlock.** Some trackers have no API Sherlock can read stats with,
such as PassThePopcorn. There, members install Sherlock's user script with a user script manager (Tampermonkey, Violentmonkey or Greasemonkey). The
setup on the tracker's page in Sherlock walks them through it. The script reads their own pages on
the tracker in their browser, at most once an hour, and sends Sherlock what they see. Sherlock never
contacts the tracker for them, and no tracker credential ever leaves the browser. These stats show as
self-reported and stay off the leaderboard. On PassThePopcorn, members can also import the past stats
the tracker shows, from before they joined Sherlock. After that, each visit also fills in the time since
the last one. What it can fill depends on the stats graphs the member unlocked there:

| Graph | Reaches back | Detail |
|---|---|---|
| Daily | 7 days | By the hour |
| Monthly | 30 days | By the day |
| Yearly | A year | About by the week |
| None | | Updates only while they browse. What they upload and download between visits counts when they come back |

The graphs only have upload, download and bonus points, and Sherlock works out the ratio. Everything else,
like seeding, is only recorded on visits. Turning the import off keeps what was imported.

Admins can switch BroadcasTheNet and HDBits to the user script too, on the tracker's page, if their rules
don't allow handing a key to another server. That deletes the members' keys; admins keep their own.

**Show stats on the tracker.** On Redacted, the script can show your buffer at the top of
every page, and what's left of it after a download on torrent pages, or after a bounty on requests. Where Redacted shows its own buffer, which counts to a 0.65 ratio, yours is added next to it. It's off until you turn it on in Settings → User script, for each browser.
The script sends nothing from Redacted, and your stats still come through your API key.

### Status checks

Every tracker can have a website, tracker and IRC check, each turned on by the admin on the tracker's
settings page. All of them start off. A check counts against the tracker's request interval
like any other request, and a 429 pauses it with the rest. Every member sees the checks that are on at
`/status` and can follow them for alerts in Settings → Notifications.

### Integrations

Integrations follow the same three choices as trackers, under Integrations in Admin → Trackers. The only
one so far is qui, which starts out as Granted only.

**qui.** In Settings → qui, add the address of your [qui](https://getqui.com) and an API key from
qui's Settings → API Keys. Sherlock reads your torrents once an hour and shows, on the dashboard and
each tracker's page, how many seed the same files on another tracker, their size and their upload.
It only sends GET requests, but a qui key can do anything you can do in qui. Admins can add a qui on
a private network or over plain HTTP. Everyone else needs a public https address, so nobody else can
make the server reach into its own network.

### Configuration

| Variable | Required | What it does |
|---|---|---|
| `APP_HOST` | Yes | The domain Sherlock runs on. Requests for other hosts are refused. |
| `RAILS_MASTER_KEY` | No | Decrypts `credentials/production.yml.enc`. Without it, Sherlock reads `credentials/production.key`. |
| `DB_PASSWORD_FILE` | Yes, or `DB_PASSWORD` | File holding the password of the Postgres user. |
| `DB_PASSWORD` | Yes, or `DB_PASSWORD_FILE` | Password of the Postgres user. Wins over `DB_PASSWORD_FILE`. |
| `DB_HOST`, `DB_PORT` | No | Where Postgres runs. Default `172.17.0.1:5432`. |
| `DB_NAME`, `DB_USER` | No | Database and user. Default `sherlockdb_prod` and `sherlockdb_prod_write`. |
| `FORCE_SSL` | No | `false` serves plain HTTP: no redirect to HTTPS, no secure cookies. Default `true`. |
| `SOLID_QUEUE_IN_PUMA` | No | Any value runs the worker inside the web container. Leave it unset only if you run `./bin/jobs start` in a container of its own. |
| `METRICS_PORT` | No | Port of the worker's own Prometheus metrics. Default `9394`. |
| `PUSHOVER_APP_TOKEN` | No | API token of a [Pushover](https://pushover.net) application. Everyone can then get status alerts on their phone; each adds their own user key in Settings → Notifications. ntfy needs no setting: each user adds a topic on ntfy.sh or their own server there. |
| `JOB_CONCURRENCY` | No | Number of worker processes. Default `1`. |
| `RAILS_LOG_LEVEL` | No | Default `info`. |

### Prometheus

- `/users/metrics` serves one user's tracker stats. Create the bearer token in Settings → Developer.
- `/metrics` on port 3000 serves app metrics. It only answers requests from private or
  loopback addresses that didn't come through a proxy (no `X-Forwarded-For` header), so scrape it
  directly, not through your public domain.
- The worker serves poll metrics (`sherlock_polls_total`, `sherlock_poll_duration_seconds`) on
  `METRICS_PORT`, in the same container.

If you lock yourself out of the admin account, run
`docker compose exec sherlock bin/rails users:reset_password[username]` to get a temporary password.

## Requesting a tracker

Sherlock reads trackers through an API that takes a per-user key (an API key or passkey), or through
the user script where a tracker has no such API. It never asks for passwords or cookies.

To get a tracker supported, open an
[issue on GitHub](https://github.com/whatstatus/sherlock/issues) with its name and URL. We'll
look at it and see whether we can get an account there to build and test it.

To work on Sherlock locally, run `bin/setup`. It starts Postgres in Docker, installs everything and
starts the app.

## Discussion

Talk about Sherlock in its thread on the Redacted forums, or in `#sherlock` on
`irc.scratch-network.net`.

## Credits

Sherlock started as a PHP app. We don't know who originally wrote it, but its source code was
maintained in [jimrollenhagen/sherlock](https://github.com/jimrollenhagen/sherlock). The icon and the
color theme come from that original.

## License

Sherlock is licensed under the [GNU Affero General Public License v3.0](LICENSE). You can run, change
and share it. If you run a changed version for other people, you have to offer them its source code.
