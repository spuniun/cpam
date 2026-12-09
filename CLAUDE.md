# CLAUDE.md

Config repo for **cpam.tv** — a personal Plex media server and its supporting stack.
This checkout (Windows/WSL) is a working copy; the live deployment lives on the Plex
server at `/home/plex/cpam` (compose files are invoked from that path by the mount
scripts). Nginx configs symlinked to `/etc/nginx/` on the server. Nothing in this
repo runs locally — changes take effect only after being pulled to the server.

## Layout

| Path | Purpose |
|---|---|
| `arrs/docker-compose.yml` | Media-management stack (`cpam-arrs`): sonarr, radarr, preradarr, lidarr, listenarr, audiobookshelf, maintainerr |
| `infra/docker-compose.yml` | Support stack (`cpam-infra`): sabnzbd, tautulli, wizarr, kometa, seerr, audiobot, doplarr, tvdb-agent, wrapperr, watchtower |
| `arrs/rules/` | Maintainerr rule groups exported as YAML (`720p_requests.yml`, `my_shows.yml`) — a readable mirror of what lives in Maintainerr's SQLite; edit here, then paste into the rule group's YAML import |
| `arrs/scripts/` | Custom scripts run by the arrs; mounted read-only at `/scripts`. The preradarr pair keeps the Pre library stocked without hand-holding: `preradarr-add.sh` (seed preradarr when Radarr gains a not-yet-released movie) and `preradarr-cleanup.sh` (drop it again once Radarr imports the real release) |
| `infra/audiobot/` | Custom Discord bot (locally built image): `/audiobooks` mints Wizarr invites for the audiobook library |
| `infra/doplarr/config.toml` | Config for doplarr_rs, the Discord `/request` bot fronting Seerr |
| `infra/kometa/` | Kometa configs (fully committed — `config.yml` uses `<<name>>` Config Secret markers, secrets live in server `.env` as `KOMETA_*`), `deploy.sh` (copy to live config dir), `error_digest.py` (daily Pushover digest of run errors) |
| `infra/tautulli/monthly_stats.py` | Cron script: posts Tautulli's 30-day most-popular movies/TV to Discord as a compact ranked list (webhook) |
| `nginx/sites-available/cpam.tv` | All `*.cpam.tv` vhosts (one server block per app) |
| `nginx/conf-available/` | Shared includes: `common.include` (TLS/headers/AI-scraper guard), `ai-blocklist.conf`, `cloudflare.ips`, `theme-park.include`, `letsencrypt.include` |
| `nginx/update-cloudflare-ips.sh` | Weekly cron: refresh `cloudflare.ips` from upstream, validate, reload nginx, then reload the edge firewall |
| `firewall/cpam-edge.sh` / `.service` | nftables table `inet cpam_edge`: 80/443 accepted only from Cloudflare ranges and private addresses, 22 only from private addresses, everything else dropped (see Nginx / edge) |
| `podcasts/fetch_feed.py` | Monthly cron: download the free episodes of the podcast feeds in its `FEEDS` table into `/home/plex/local-sorted/Podcasts/<name>` before they age out of the feed (Hardcore History moves them into the paid archive); skips files already on disk |
| `podcasts/abs_match.py` | Bulk-match Audiobookshelf podcast episodes to feed data by **episode number** (ABS's own quick match is a near-exact title search that misses filename-style tags); `--import` applies `podcasts/metadata/*.json` for episodes older than the feed |
| `podcasts/metadata/` | Episode metadata scraped for shows whose feeds no longer list them: `hardcore_history.json` (dancarlin.com product pages, all 74 shows), `weird_medicine.json` (2015 libsyn feed + libsyn monthly archive + RiotCast pages via the Wayback Machine, 419 records incl. the PREMIUM sequence) |
| `plex/backdate-archive-added.py` | Set `addedAt` to the original air date for the Plex Archive collection, and lock it (`--apply`, `--rollback FILE`) |
| `mnt_plex.sh` / `umnt_plex.sh` | Bring the storage + arrs + Plex up / down (see boot order below) |
| `syncclouds.sh` | rclone-copy local encrypted media → Google Drive (`gdrive:/cpam`) |
| `autoclean.sh` | Delete oldest local media files when disk usage exceeds a threshold |

## Storage architecture (the part that's easy to break)

Media lives in **encfs-encrypted** directories, merged with **unionfs**:

- `/home/plex/.local-sorted` — encrypted local media (ciphertext)
- `/home/plex/local-sorted` — decrypted local view (encfs mount, **RW**)
- `gdrive:/cpam` → rclone systemd service → `/home/plex/.gdrive-sorted` ciphertext → `/home/plex/gdrive-sorted` decrypted view (**RO**)
- `/home/plex/sorted` — unionfs copy-on-write merge (`local=RW : gdrive=RO`) — **this is what Plex and every container mounts**

`mnt_plex.sh` order matters: rclone service → encfs local → encfs gdrive → unionfs →
`docker compose up` (arrs) → 30s sleep → plexmediaserver. `umnt_plex.sh` is the exact
reverse. Containers started while `/home/plex/sorted` is unmounted will see an empty
dir and can wreak havoc (e.g. arrs mass-deleting "missing" media) — never reorder.

### Encrypted path mappings in `syncclouds.sh`

`TOP_LEVEL_SYNCS` and `TV_SYNCS` map plaintext labels to **encfs ciphertext directory
names** (the gibberish like `m,UWYtVSWaa0IRClxXkOjDDX` = Seinfeld). These are correct;
do not "fix" or normalize them. To add a new show, get its ciphertext name with:

```sh
ENCFS6_CONFIG=/home/plex/encfs6.xml encfsctl encode /home/plex/.local-sorted "TV/Show Name"
```

then add a `"Label|ciphertext"` entry. TV entries are relative to the TV dir
(`XHiIBA-,pmPm6r1We6DzwWh4`); top-level entries are relative to `LOCAL_BASE`.
`autoclean.sh` has its own separate plaintext `SEARCH_DIRS` list — the two lists are
maintained independently and are intentionally not identical (autoclean only lists
what's safe to evict locally, i.e. content already synced to gdrive).

### Never rewrite mtimes under `/home/plex/sorted`

Changing file timestamps on the union looks harmless and is not. Most archived
media is on the **gdrive RO branch** — measured at 4196 of 4385 files (3.9 TB)
across just the first 20 of the 84 Archive shows. A `utimes()` there either fails
or triggers **unionfs copy-up**, pulling terabytes back down from Google Drive
onto local disk. On the local branch it is no better: `syncclouds.sh` uses
`rclone copy`, which compares size **and modtime**, so every touched file looks
modified and gets re-uploaded.

This comes up because rewriting mtimes looks like a way to control Plex's
`addedAt`. It is not — see below, Plex uses first-scan time, so the rewrite
would cost terabytes of transfer and change nothing.

## Docker stacks

- `.env` on the server is **not** committed (and is gitignored). It currently must
  provide: `PUID`, `PGID`, `TZ` (optional), `AUDIOBOT_DISCORD_TOKEN`, `CPAM_GUILD_ID`,
  `AUDIOBOT_CHANNEL_ID`, `WIZARR_API_KEY`, `DOPLARR_DISCORD_TOKEN`, `SEERR_API_KEY`,
  `TAUTULLI_API_KEY`, `STATS_WEBHOOK_URL` (Discord webhook — treat as a secret),
  `PUSHOVER_APP_TOKEN`, `PUSHOVER_USER_KEY` (kometa error digest), and the kometa
  Config Secrets: `KOMETA_PLEXTOKEN`, `KOMETA_TMDBKEY`, `KOMETA_TAUTULLIKEY`,
  `KOMETA_OMDBKEY`, `KOMETA_MDBLISTKEY`, `KOMETA_RADARRKEY`, `KOMETA_PRERADARRKEY`,
  `KOMETA_SONARRKEY`, plus `TVDB_API_KEY` (TheTVDB v4), optional `TVDB_PIN`, and
  `TVDB_AGENT_ADMIN_TOKEN` for tvdb-agent. (No `KOMETA_TRAKT*` — Kometa no longer supports Trakt, see below.)
  Don't hardcode UIDs or secrets into the compose files. Note there are **two**
  uncommitted env files, one per stack: the list above is `infra/.env`, while
  `arrs/.env` holds `PUID`/`PGID`/`TZ` plus `PRERADARR_API_KEY` and `PLEX_TOKEN`
  for the preradarr scripts below.
- **Host cron** (not compose): `infra/tautulli/monthly_stats.py` runs on the 1st of
  the month, sourcing the same `.env` (`set -a; . .env; set +a`). It fetches
  `get_home_stats` from Tautulli on localhost:8181 and posts one compact webhook
  message (two ranked-list embeds, no posters — a deliberate choice, twice over:
  poster-per-title made posts huge, and image URLs via Tautulli's proxy would leak
  the API key into embeds). Webhook calls need a non-default User-Agent or
  Cloudflare 403s them (error 1010).
- The infra stack also joins an **external** `cpam-shared` network (wizarr, audiobot);
  it must exist on the server before `up`. Wizarr's port is loopback-only
  (`127.0.0.1:5690`) — it's reached via nginx (`invite.cpam.tv`) and
  container-to-container.
- arrs stack pins subnet `172.28.0.0/16`. Host LAN IP is `172.20.20.250` — that's the
  address nginx proxies to and the compose port bindings serve on.
- **listenarr's download client is a remote qBittorrent on unitmonkey**, reached
  through a host systemd unit that is *not* in this repo:
  `/etc/systemd/system/qbt-tunnel.service` runs
  `ssh -NT -p 29876 -L 172.28.0.1:8081:127.0.0.1:10252 spuniun@unitmonkey.cpam.tv`
  as `plex`, i.e. the qBittorrent WebUI is bound on the **arrs bridge gateway**
  (`172.28.0.1`, the host side of the pinned `172.28.0.0/16` subnet) so only
  containers on that network see it — Listenarr's client is `http://172.28.0.1:8081`.
  Completed downloads arrive via the separate `rclone-unitmonkey.service` SFTP
  mount at `/mnt/sftp/unitmonkey` (the container's `/downloads`). If Listenarr
  reports the client unreachable, check `systemctl status qbt-tunnel` first — it
  was found stopped *and disabled* in Sep 2026 (stopped Jul 23, never re-enabled),
  which is exactly this symptom; `systemctl enable --now qbt-tunnel`. A 403 from
  `curl 172.28.0.1:8081/api/v2/app/version` means the tunnel is fine (qBittorrent
  refuses unauthenticated API calls); connection refused means it is not.
- **`rclone-unitmonkey.service` must keep `RCLONE_VFS_FAST_FINGERPRINT=true`** (host
  drop-in `/etc/systemd/system/rclone-unitmonkey.service.d/fast-fingerprint.conf`,
  not in this repo). The VFS cache fingerprints a file on open, and on the sftp
  backend that fingerprint includes a hash, i.e. a full remote `md5sum` of the file
  over ssh. Found Nov 2026 when Sonarr ffprobed a 350 GB UHD disc folder: one open of
  a 38 GB `.m2ts` took ~3 minutes, was re-hashed on the next open, pinned unitmonkey's
  disk at 99% util, 504'd ruTorrent and stalled every import behind it (Sonarr's
  `ProcessMonitoredDownloads` is serial). With the flag the same open takes 0.5 s.
  Diagnose with `pgrep -a md5sum` on unitmonkey. Remounting leaves the containers on
  a dead bind mount, so stop sonarr, radarr, preradarr, lidarr and listenarr first
  and start them again once the mount is back.
- **Listenarr's built-in Discord bot must reach the API on loopback.** The
  bot is a node child process (`/app/tools/discord-bot/index.js`) that Listenarr
  starts from Settings, and it calls *back into Listenarr* at
  `LISTENARR_PUBLIC_URL` — that env var is read by nothing else (checked both
  DLLs) and the bot never uses it for links, only for API/hub calls. With the
  public hostname it went out through Cloudflare and back into nginx, where the
  scraper guard 403'd its `node-fetch` UA on `configuration/settings`; the bot
  treats that as "no settings", never logs into Discord, and exits 0 — the UI
  shows it as `start-bot` 500 / bot stopped. Hence
  `LISTENARR_PUBLIC_URL=http://127.0.0.1:4545` in `arrs/docker-compose.yml`.
  Two leftovers are upstream and harmless: the SignalR negotiate still 401s
  (the bot sends the API key as `Authorization: Bearer`, which the server does
  not accept — `X-Api-Key` and `?access_token=` do), so settings changes need a
  bot restart rather than propagating live; and `EACCES … bot-session.log`
  (the bot tries to write into the image's read-only tool dir).
  Test: `POST /api/v1/discord/start-bot`, then `GET /api/v1/discord/bot-status`
  should stay `isRunning: true` and the log should show `Discord client ready`.
- **audiobookshelf**: config + metadata volumes MUST stay on plain local disk
  (SQLite over encfs/union mounts corrupts). Library dirs are mounted read-only —
  the arr apps own writes to media files. Its port is bound to loopback only
  (`127.0.0.1:13378`); it is reached exclusively via nginx (`listen.cpam.tv`).
- **kometa** runs as a daemon (`restart: unless-stopped`) and relies on its internal
  scheduler (daily at 05:00). A manual `docker exec kometa python kometa.py …`
  starts a *second* process against the same `config.cache` SQLite file — check the
  daemon is idle first (`docker stats --no-stream kometa`, and its stdout tail reads
  "N Hours until the next run"). Overlapping runs also split the morning across two
  log files, since `meta.log` only ever holds the most recent run. Restarting the
  container does not trigger a run; it waits for the schedule. Its config dir on the
  server is `/var/lib/plexmediaserver/.config/plex-meta-manager/config/` (legacy PMM
  name);
  the compose mount is that dir, not the repo — deploy config changes with
  `infra/kometa/deploy.sh` after a git pull. The committed `config.yml` contains no
  secrets: `<<name>>` markers are Kometa **Config Secrets**, resolved at runtime
  from the `KOMETA_*` env vars the compose file passes in from `.env` (secret names
  must not contain underscores). `deploy.sh` is a plain copy of the four yml
  files. Never commit a config.yml with real tokens inlined.
- **Kometa has no Trakt support — keep the string `trakt` out of its YAML.**
  Kometa 2.5.0 (auto-updated by watchtower, Sep 22 2026) removed Trakt entirely.
  Before building anything, `util.remove_trakt` strips every key *and every string
  value* containing "trakt" and logs one `Trakt is no longer supported` ERROR per
  file. Collections whose only builder was a `trakt_list` were left with
  `No builders were found` and went unmanaged. Collections with other sources kept
  running in `sync` mode and silently dropped the Trakt-only titles. The string
  match also caught `mass_audience_rating_update: mdb_trakt` (MDBList's rating, not
  the Trakt API), which turned the TV library's rating update into a no-op.
  Replacements, in order of preference: `tmdb_collection` for franchises
  (TMDb-maintained, no account); the lists the `universe` default already uses for
  Marvel/DC; a vetted `mdblist_list`; and `tmdb_movie` pins, with a title comment,
  for shorts and specials no maintained list carries. SIMKL is *not* a
  replacement — Kometa's SIMKL module has only `simkl_trending`/`simkl_dvd`, no
  user lists. The pre-removal membership came from the `Removed from … Collection`
  lines in the first 2.5.0 run's log plus the frozen Plex collections. The
  `universe` template cannot pin single movies, so the two Deadpool shorts in
  X-Men Universe that no public list carries live in our own TMDb list
  `8701373` (account `spuniun`), passed as `tmdb_list_xmen`. Setting any
  `*_list_<key>` override turns off the default's own list for that key, which
  is why `imdb_list_xmen` restates the default IMDb list. Editing that TMDb list
  needs a login session (`/3/authentication/token/new`, approve in the browser,
  `session/new`); reading it needs only the API key.
- **Don't set `radarr.add_existing: true`** on the Movies library. It injects
  `add_existing` into every builder's `item_details`, which makes Kometa reload
  each item of every collection *and playlist*. Reloading a playlist item drops
  the `playlistItemID` that Plex only returns on the playlist endpoint; movies
  survive it (they're already in the per-library reload cache) but episodes do
  not, so every episode move becomes `PUT /playlists/<id>/items/None/move` → 404.
  That was 340 errors/run and left the `(Timeline Order)` playlists with movies
  ordered and episodes stuck where they were appended.
- **Known upstream failure: the TMDb episode cache wedges.** When TMDb renumbers
  a show's episodes, the stale row in `config.cache`'s `tmdb_episode_data2` keeps
  the old numbering while the rebuild claims the same `episode_id`, violating the
  unique index on `(episode_id, language)`. Kometa logs one CRITICAL and carries
  on, so it hides easily — but it aborts the whole library-operations phase, which
  silently stopped part-way through the TV library for days. Fix: stop the
  container, `DELETE FROM tmdb_episode_data2;` (pure cache, rebuilt on the next
  run), restart. Expect it to recur whenever TMDb renumbers again.
- **Host cron** (kometa): `infra/kometa/error_digest.py` runs daily after the 05:00
  kometa run, parses `logs/meta.log`, and sends one Pushover digest of the run's
  deduped errors — deliberately a single message per run (the per-error webhook
  would flood the phone). It sends **only when there is something actionable**: a
  run whose errors are all `BENIGN` (or that has none) is silent. It no longer
  doubles as a daily heartbeat, so the stale-log check carries that job instead —
  a `meta.log` untouched for 26h still pushes "no recent run ⚠️", as does a
  missing log.
  CRITICALs are ranked first (they fire once, so frequency ranking buries them).
  Error classes that fire every run and that no config change can fix — TVDb-vs-
  TMDb episode numbering, MDBList gaps, resolution overlays finding no items — are
  listed in `BENIGN` and collapsed onto one `+N benign` tail line rather than
  hidden; `--show-benign` lists them individually. Only add a pattern to `BENIGN`
  after tracing it to its source. Needs `PUSHOVER_APP_TOKEN`/`PUSHOVER_USER_KEY`
  from `.env`; `--dry-run` prints instead of sending.
- **maintainerr** (`arrs` stack, :6246) applies retention rules and deletes through the
  Radarr/Sonarr/Plex/Tautulli **APIs**, never the filesystem — so it gets no
  `/home/plex/sorted` mount, and the optional leftover-folder cleanup (which would
  need one) stays off deliberately. Its data dir is
  `/var/lib/plexmediaserver/.config/Maintainerr` (SQLite → plain local disk). Unlike
  the lscr.io arrs it takes no `PUID`/`PGID` env; the image runs as
  `user: ${PUID}:${PGID}`. Radarr/Sonarr are reachable by container name in the same
  stack, but Plex (`172.20.20.250:32400`) and Seerr/Tautulli (infra stack) must be
  addressed by host IP + published port.
  It has **no login of its own** and `GET /api/settings/database/download` returns the
  whole database, plex token and arr keys included — so its port is loopback-only and
  `manage.cpam.tv` is the only route in. Auth is a **Cloudflare Access** policy on that
  hostname; the vhost additionally refuses any request lacking the
  `Cf-Access-Jwt-Assertion` header that Access adds, so it fails closed if the policy
  is ever removed (a bare 403 instead of a CF login page means Access is not in front).
  The vhost needs `proxy_buffering off` — the Logs and task-progress pages are SSE
  (`/api/logs/stream`, `/api/events/stream`) and look frozen without it. No websockets.
  Rules are mirrored in `arrs/rules/*.yml`; the round-trip is
  `POST /api/rules/yaml/{encode,decode}` — decode takes `{yaml, mediaType: "season"}`,
  encode takes `rules` as a JSON **string**, not an array (an array answers the
  unhelpful `Invalid input`) —
  and `POST /api/rules/test` `{rulegroupId, mediaId}` evaluates one item read-only,
  returning every rule's operands and verdict — the way to check a change without
  running the group. To dry-run a *whole* edit, create a second group with
  `isActive: false` + `keepInMaintainerrOnly: true` (DB-only, no Plex collection),
  test against it, then `DELETE /api/rules/<id>`.
  **Section semantics:** within a section rules apply left to right (`A AND B OR C`
  = `(A AND B) OR C`); a section's *first* rule's operator joins that whole section
  to the accumulated result. `CONTAINS_ALL` against an **empty** right-hand list is
  `false`, not vacuously true.
- **Watch state comes from Plex, not Tautulli, in `my_shows.yml`.** Tautulli's
  history has holes — plays it never saw (it was down, or the item was marked
  watched) leave no row, and one missing episode empties
  `Tautulli.sw_allEpisodesSeenBy` for the whole season, so a season you finished
  reads as unwatched forever. Measured: King of the Hill S2 had 22 of 23 episodes in
  Tautulli and 23 of 23 in Plex's own `/status/sessions/history/all`. The `Plex.*`
  equivalents (`sw_allEpisodesSeenBy` id 12, `sw_watchers` 18, `sw_lastWatched` 13)
  read that history instead, and Maintainerr snapshots it per library rather than
  making a call per episode. Swapping the four Tautulli terms for Plex ones added 7
  of 713 seasons and removed none. Keep both sides of a comparison on the same
  source — mixing them silently loosens it, since Tautulli's rows are a subset.
  Tautulli remains the only source with per-user props (`lastViewedAtByUser`), which
  `my_shows.yml` does not use.
- **`my_shows.yml` is `(I finished it) AND (everyone finished OR nobody watched in
  76 days)`.** Section 0 ends with `Plex.sw_allEpisodesSeenBy CONTAINS spuniun`;
  section 1 is `CONTAINS_ALL Plex.sw_watchers` OR `Plex.lastViewedAt BEFORE 76 days`.
  The grace period is deliberately coarse: no rule property answers "when did the
  person who is *behind* last watch", so the season-wide last view stands in. A
  season therefore waits 76 days from the last activity of any kind, which is
  stricter than 76 days from the laggard's last view, never looser. 76 matches rule
  group 1 (`6566400` seconds).
- **The staleness date must be `lastViewedAt` (Plex id 7), never `sw_lastWatched`
  (13).** Despite the name, `sw_lastWatched` — "Newest episode view date" — is *not*
  the newest view. Both getters sort the season's history by episode index and return
  the top row's date, so it answers "when was the furthest-along episode watched".
  Once anyone has reached the finale, that date freezes while other people work
  through the early episodes, and a staleness test on it fires while a season is
  being actively watched. Measured on the first cut of this rule: 6 of 13 collected
  seasons had real views inside the 76-day window that `sw_lastWatched` could not
  see — A Knight of the Seven Kingdoms S1 read 2026-02-26 while someone watched E4
  that same morning. `lastViewedAt` is a true max over the season's history (plus the
  item's own `lastViewedAt` as a floor) and is the only one of the two safe for a
  "nobody has touched this" test. `Tautulli.lastViewedAt` (id 4) is the equivalent on
  that side. The same trap is live in `720p_requests.yml` section 1, masked only by
  Tautulli's shallower history.
- **Sonarr's `4K` profile (id 7) ranks WEB-2160p *above* Bluray-2160p, cutoff
  WEB-2160p — on purpose, for Plex playback rather than bit-for-bit quality.**
  Nearly every 4K play is remote (Tautulli, Nov 2026: 2296 of 2297 over a year),
  and direct play collapses with bitrate: 24% of <30 Mbps files direct played, 1% of
  30–50 Mbps, 0 of 71 at 50 Mbps+, where 76% were downscaled through the UHD 630.
  UHD discs are the worst case on all three axes: ~70 Mbps, Dolby Vision **profile 7**
  (FEL; clients that do DV want profile 5/8, which is what WEB releases carry), and
  TrueHD (transcoded in 405 of 417 plays). WEB-DL is ~15–20 Mbps HEVC, DV P8 with
  HDR10 fallback, and DD+ Atmos. Bluray-2160p stays allowed as the fallback for
  disc-only titles. **Radarr's `4K` profile (id 7) has the same order and cutoff**:
  its Bluray-2160p files are mostly 38–45 Mbps encodes rather than full-bitrate rips,
  but 4K movie plays went 18% direct play under 30 Mbps vs 0 of 86 at 30–50 Mbps,
  and 59 of the 64 carry lossless audio.
  Both apps also have a **`DV without HDR10`** format
  (`^(?!.*\bHDR).*\b(DV|DoVi)\b` on the release title, -5 in the 4K profiles) for
  Dolby Vision-only (usually profile 5, ATVP/some DSNP) releases, which have no HDR10
  base layer for non-DV clients; no such file has ever been played here, so it is a
  preference, not a ban. (It replaced the `DoVi` / `.DV.` ignored terms in Radarr's
  release profile, which rejected *every* DV release — hybrids with an HDR10 fallback,
  the best-playing kind here, included. Don't put them back.) It ranks within a quality tier — it does not push a WEB
  release below Bluray-2160p. Sonarr's 4K `minFormatScore` must stay **-9**: that is
  what rejects `EVO = -10`. Radarr's is -10 so the -5 is not a rejection.
  **Custom formats: a negative score on something the renamed file reveals but release
  titles omit makes an upgrade loop.** Existing files are scored on their *filename*,
  and the naming format writes `{MediaInfo.AudioCodec}` etc. into it. The old
  `TrueHD = -1` format scored every disc file -1 after import, while the same content
  without "TrueHD" in its name scored 0 — a +1 "upgrade" that grabbed the x265 re-encode
  over the untouched `H265-BRAVERY` House of the Dragon S3, and would have ping-ponged
  back. Penalise only things that appear in both (group names, `AMZN`); for MediaInfo
  attributes use positive scores or none.
- **preradarr add** (`arrs/scripts/preradarr-add.sh`) is the other half of the
  preradarr pair: a Radarr **Custom Script** connection ("Preradarr Add", on
  **Movie Added** only) that copies a newly added movie into preradarr when the
  digital release is not out yet. Between it and the cleanup script below, the Pre
  library never needs a manual add or remove — a Seerr request or a hand-add in
  Radarr seeds the pre copy, and Radarr's own import takes it away again.
  **The availability test is the whole point of the script**, and it is not one
  field. `digitalRelease` is null for most of the library (every pre-streaming-era
  film, and plenty of new ones until a date is announced), so it can only ever be a
  *positive* signal — a movie is out when `digitalRelease` or `physicalRelease` has
  passed, **or** when Radarr's own `status` is `released`, which skyhook sets from
  the same dates. Measured over all 3768 movies: 33 candidates, and not one
  `status != released` movie had a past digital date, so the two tests never
  disagree — the explicit date checks exist to stay correct if skyhook lags, not to
  patch a known gap. Cross-checked against the hand-built Pre library, the rule
  reproduced 28 of its 30 entries.
  Also note **`Radarr_Movie_Digital_Release_Date` does not exist** — the MovieAdded
  environment carries only `In_Cinemas_Date` and `Physical_Release_Date` (confirm
  with `strings -el Radarr.Core.dll | grep Radarr_`), which is why the script reads
  the movie back from Radarr's API instead of trusting its own event.
  It needs Radarr's API key for that and takes it from `/config/config.xml` — inside
  the radarr container that *is* Radarr's key, so there is no new secret in
  `arrs/.env` and no compose change (`RADARR_API_KEY` overrides if ever needed).
  Adds are POSTed from preradarr's own `/movie/lookup/tmdb` result so preradarr
  keeps the title/slug/images it resolved, with root `/movies`, quality profile
  `Any`, `monitored`, `minimumAvailability: announced` and a search on add —
  matching how the library was built by hand. Duplicate `tmdbId`s are skipped.
  Test with `docker exec -u abc radarr /scripts/preradarr-add.sh --test`;
  `--list` prints an add/skip verdict and its reason for every Radarr movie (~4s,
  one jq pass — classifying per movie meant 3768 jq processes), and `--sync`
  backfills every eligible movie that is not in preradarr yet, sleeping
  `SYNC_DELAY` (3s) between adds so it does not fire 30 indexer searches at once.
  `--sync --dry-run` first. Nothing here touches the filesystem — adds go through
  the API — so unlike the arrs themselves it is safe to run with the union mount
  down; it just queues work.
- **preradarr cleanup** (`arrs/scripts/preradarr-cleanup.sh`) is the reverse of the
  above: a Radarr **Custom Script** connection ("Preradarr Cleanup", on
  Download/Upgrade) that deletes the
  matching movie from preradarr once Radarr imports the real release, then refreshes
  the Plex **Pre** library (section 2) and empties its trash so the item actually
  leaves the view instead of lingering as unavailable. It exists because Maintainerr
  *cannot* do this: its rules evaluate the Plex **Movies** library, while the preradarr
  copy lives in the separate **Pre** library, so a Movies-side match never reaches the
  Pre item. Radarr's own import event is the only place that knows both.
  Matching is by `tmdbId`, falling back to `imdbId`. It deletes with
  `deleteFiles=true` and **no** import exclusion (`PRERADARR_EXCLUDE=true` opts in):
  preradarr has no import lists, so nothing re-adds a deleted title, and an exclusion
  is a global blocklist that would also block a future deliberate add.
  The script is mounted **read-only straight from the repo**
  (`/home/plex/cpam/arrs/scripts:/scripts:ro`), so a `git pull` is the whole deploy —
  no copy step like kometa's `deploy.sh`. Credentials come from the container env
  (`PRERADARR_API_KEY`, `PLEX_TOKEN` in `arrs/.env`), which Radarr passes through to
  custom scripts; changing them needs `docker compose up -d radarr`, not merely a
  restart of Radarr. It logs to `/config/preradarr-cleanup.log` (host:
  `/var/lib/plexmediaserver/.config/Radarr/`), self-truncating at 1 MB — deliberately
  *not* `/config/logs/`, which Radarr's own log-cleanup task prunes.
  Two Plex API details worth keeping: `/library/sections/N/refresh` answers **GET**
  but `/library/sections/N/emptyTrash` answers **PUT** only (GET and POST both 404,
  which reads like a wrong URL rather than a wrong verb); and Plex does **not**
  guarantee attribute order in the section list — `refreshing=` currently precedes
  `key=`, so the scan-completion poll must not assume an order, or it silently never
  matches and burns the full timeout on every single import.
  Test with `docker exec -u abc radarr /scripts/preradarr-cleanup.sh --test`;
  `--list` dumps preradarr's movies, and `--dry-run` with `radarr_*` env vars set
  resolves a match without deleting. Radarr's own Test button reaches the same check
  via `radarr_eventtype=Test`. (Unrelated: the older `Telegram` custom script
  connection is dead — every event is false and its `/usr/bin/python3.6` no longer
  exists in the image.)
- **Host cron** (nginx): `nginx/update-cloudflare-ips.sh` runs weekly (Mon 04:30) and
  refreshes `conf-available/cloudflare.ips` from `cloudflare.com/ips-v4`/`-v6`. Drift
  here fails *silently* — `set_real_ip_from` stops matching a new edge range and every
  log line and `X-Real-IP` from it shows a Cloudflare IP instead of the real client.
  It compares the ranges as a **set**, not byte-wise, so an upstream reordering is not
  treated as a change (that would mean a pointless reload and an alert listing nothing
  added or removed). It refuses to write unless both lists parse as CIDRs and clear a
  minimum count — a soft 301 or an error page that still returns 200 would otherwise
  blank the file and break real_ip on every vhost. On failure or a rejected
  `nginx -t` it rolls back and leaves the old file in place. It writes with `sudo tee`
  because the repo copy is root-owned, and it deliberately **does not git commit** —
  expect a dirty working tree after a real change. `--dry-run` previews, `--list`
  compares. Pushover keys are optional (missing = log only, never fatal).
- **Host cron** (podcasts): `podcasts/fetch_feed.py` runs monthly (2nd, 03:00) and
  downloads whatever is in each feed of its `FEEDS` table and not yet on disk. Dan
  Carlin's feed only keeps ~13 shows free; older ones move into the paid archive, so
  each show has to be caught while it is still listed. Files are named by the
  enclosure URL basename (`dchha63_…mp3`), which is how the library has been named
  since show 59 and is the dedupe key — same basename present means skip. It
  writes to the encfs RW view, `/home/plex/local-sorted/Podcasts/`, and refuses to
  run unless that is a mountpoint: with encfs down the path is a plain empty dir and
  anything written there is plaintext that vanishes when encfs comes back.
  Downloads go to `.part` and are renamed only when the byte count matches the
  server's Content-Length (`http.client` returns `b''` instead of raising when a
  transfer is cut short); a leftover `.part` is resumed with a Range request next
  run. The feed's `enclosure length` is *not* trusted — it was off by 128 bytes to
  2.4 MB on 4 of the first 6 files. Podcasts are local-only (not in `syncclouds.sh`
  or `autoclean.sh`) and served by Audiobookshelf via its read-only
  `/home/plex/sorted/Podcasts` mount; ABS picks new files up on its own library
  scan, nothing here triggers one. `--list` shows have/missing per item,
  `--dry-run` reports without fetching. No secrets. Adding a feed is one line in
  `FEEDS` — the Addendum feed (`dchhaddendum.libsyn.com/rss`) is the second entry;
  unlike the main feed it lists every episode, so it is just kept current.
  Log: `/home/plex/podcasts.log`.
- **Audiobookshelf podcast episode metadata** (`podcasts/abs_match.py`, needs
  `ABS_API_KEY` from the repo-root `.env` — a third uncommitted env file, holding
  only that key). ABS fills episode details only for episodes *it* downloads;
  scanned files get the ID3/filename title and nothing else until someone presses
  Match. Its quick match (`POST /api/podcasts/<id>/match-episodes`, also run by
  the podcast-level Match button) is fuse.js on the title at threshold 0.1, so
  `dchha64 Supernova in the East III` never meets `Show 64 - …`, and when it does
  fire it can pair the wrong pair: it had matched file `100 - Prepare to Be
  Disappointed` to `300 - … Again`. The script instead keys on the episode number
  (regexes per podcast in `PATTERNS`, filename side and feed-title side), demands
  a title similarity ≥ 0.5 on top (premium/bonus items reuse numbers), treats a
  matched episode whose title number disagrees with its filename as a wrong match
  to redo, and writes the same fields a UI match would through
  `PATCH /api/podcasts/<id>/episode/<epId>`. Feeds are parsed by ABS itself
  (`POST /api/podcasts/feed`) so the fields are identical to a UI match; the
  container **cannot reach web.archive.org**, so archived feeds go through
  `--import` as saved RSS files instead. Two API details: `/api/podcasts/<id>/…`
  takes the **library item** id, not the `media.id` the DB shows (404 otherwise);
  and the PATCH runs descriptions through an HTML sanitizer, so compare text, not
  markup, or every run rewrites every description. Weird Medicine files PREMIUM
  episodes as `<main ep>.<premium #>` (`238.05 - PREMIUM - …`) while the feed
  numbers them `05 - PREMIUM - …` as a separate sequence — the regex's optional
  group 2 keys those as `P5`. Source precedence for `weird_medicine.json` was live
  feed (exact timestamps + enclosure) > 2015 libsyn feed (exact timestamps) >
  libsyn monthly archive pages > RiotCast show pages (date only, stored as noon
  UTC). Five WM files match no source and keep their tag data (`010A`, `025 Mad
  Scientist Party Hour`, `035` — its tag says it is really "010 - Asscrack
  Challenge" — `Miserable Music Bed`, and nothing for `Hardcore Game of Thrones`,
  which has no feed at all). Re-run after a library rebuild:
  `abs_match.py` (live feeds, all three) then `--import podcasts/metadata/<show>.json <title>`;
  every run is idempotent and `--dry-run` shows the diff.
- **tvdb-agent** (`ghcr.io/johnfawkes/tvdb-custom-agent`, infra stack) is a Plex
  **custom metadata provider** (PMS ≥ 1.43) serving TV metadata from TheTVDB v4 —
  the replacement for Plex's built-in TVDB support, which Plex is dropping. The
  image is **pinned to a commit tag** (`sha-…`), not `:latest`: the repo was weeks
  old with no releases when added (Dec 2026), so watchtower must not pull whatever
  lands on main. Bump the sha by hand after reading the diff. Port is loopback-only
  (`127.0.0.1:8000`; Plex runs on the host); no nginx vhost, the `/admin` page
  (header `X-Admin-Token`) is reached from the box or over SSH. It reuses
  `KOMETA_TMDBKEY` for TMDB ratings/ids; MDBList is left off so it does not eat
  Kometa's daily quota. **No Plex token is given to the container** — the providers
  were registered from the host with Plex's API rather than the agent's own
  "Register in Plex": `POST /media/providers/metadata?uri=…` then
  `POST /media/providers/metadata/group?title=…&primaryIdentifier=…`. Registered:
  default / DVD / absolute order (providers 10–12, agent groups 8–10,
  identifiers `tv.plex.agents.custom.tvdbcustomagent[.dvd|.absolute]`). Plex
  caches a provider definition until it restarts. Data:
  `/var/lib/plexmediaserver/.config/tvdb-agent/{data,config}`.
  **No library uses it yet**, deliberately. Switching a library's agent re-matches
  every show and changes every GUID, and Kometa cannot read this agent's GUIDs
  until Kometa-Team/Kometa#3991 is in a release — switching the TV library before
  then breaks its collections. First candidate is `Da Ali G Show (US)` (see Plex
  metadata), once the legacy thetvdb agent actually goes away.
  **A show can't be Fix-Matched to it inside a Plex Series library.** Plex fetches
  an item's metadata through the *library's* agent group; an item whose GUID
  belongs to a provider outside that group just logs `failed to find provider
  group for item N` on every refresh and stays blank. Adding the TVDB provider as
  a **secondary** in a group whose primary is Plex Series does not fix it either
  (tested Dec 2026 on a throwaway library): Plex demands a result from the
  primary — `Primary provider tv.plex.agents.series failed to return a result …,
  skipping item` — and secondaries only add to it (a Plex-matched show gained a
  `tvdbcustomagent://` Guid and nothing else). Making TVDB the primary would
  re-GUID the whole library. So a show missing from Plex Series needs a library
  whose agent *is* the TVDB one. Agent-group items are edited with
  `PUT /media/providers/metadata/group/<id>/items/<providerId>?after=<itemId>`
  (what Plex Web sends).
- **watchtower** auto-updates all containers daily at 4am and prunes old images.
- **wrapperr** has a known TODO: its config volume mapping (`/opt/wrapperr:/app/config`)
  must exist before cutover (see inline `FIX` comment).
- Container configs live in a mix of `/opt/<app>` and
  `/var/lib/plexmediaserver/.config/<App>` on the server — match the existing pattern
  for the app family when adding services.

## Plex metadata

- **`addedAt` comes from first-scan time, not file mtime.** Spot-check: Looney
  Tunes files with mtime `2016-01-18` carry `addedAt` `2017-02-18`. Where the two
  agree it is only because the file was downloaded and scanned the same day.
- **Editing metadata in SQLite does not stick.** A raw `UPDATE` against
  `com.plexapp.plugins.library.db` changes the value but not the **lock flag**, so
  Plex still considers the field its own and recomputes it on the next refresh.
  Edit through the API instead — `PUT /library/sections/4/all?type=2&id=<rk>
  &addedAt.value=<epoch>&addedAt.locked=1`. The `.locked=1` is the part that
  survives. Same pattern for any field (`title.value`/`title.locked`, …).
- The **Archive** collection (section 4, ratingKey 30312 — 84 shows / 470 seasons
  / 7092 episodes) has `addedAt` backdated to each item's original air date by
  `plex/backdate-archive-added.py`. 176 episodes carry no air date of their own
  (117 of them Game of Thrones extras) and fall back to their season's earliest,
  then the show's. Re-run after adding shows to Archive; it is idempotent.
- **The Maintainerr Archive exclusion is load-bearing — do not remove it.**
  Rule group 1 (`720p requests: consumed or stale`) matches on
  `sw_lastEpisodeAddedAt BEFORE 6566400` (76 days). Every backdated Archive show
  now satisfies that by *decades*. The only thing standing between the archive and
  a 14-day deletion countdown is the `sw_collection_names_including_parent
  NOT_CONTAINS "Archive"` condition that opens both rule groups. Verified safe:
  group 1 is `(S0 AND S1) OR S2` where S0 and S2 both open with that guard (S1 is
  AND-joined to S0), and group 2 is a single all-AND section that also opens with
  it. Decode rule ids with `GET :6246/api/rules/constants` and the
  `RulePossibility`/`RuleOperators` enums in
  `/opt/app/packages/contracts/dist/rules/constants.js` inside the container —
  `action 9 = NOT_CONTAINS`, `5 = BEFORE`, `AND = 0`, `OR = 1`.
- **Backdating is Kometa-neutral — nothing in the TV Shows pipeline keys on
  `addedAt`.** Worth stating because the collection names imply otherwise:
  `New Episodes` and `Newly Released` (from `default: basic`) are Plex
  **smart filters** on `episode_air_date` (last 7 days) and `release` (last 90),
  i.e. *air* date, not *added* date — and being smart filters, Plex evaluates them
  live rather than Kometa rebuilding membership each run. The `imdb`, `emmy` and
  `tautulli` defaults and `config.yml` contain no added-date term either. The only
  things that read `addedAt` here are Plex's own Recently Added hub (the point of
  the exercise) and Maintainerr rule group 1 (see the warning above).
- **Legacy metadata agents:** items keep their old agent when a library's agent is
  changed — the section-level `agent` attribute only says what *new* matches use.
  Detect per item by GUID prefix (`plex://` = modern, `com.plexapp.agents.*` =
  legacy), not by the library setting. Section 8 (Selfcare) is deliberately still
  `com.plexapp.agents.none`: it is MasterClass/workout content that mostly does not
  exist as TV series upstream, so the thetvdb guids on it would be junk matches.
- **`Da Ali G Show (US)` must stay on the legacy thetvdb agent.** Plex's provider
  has only one "Da Ali G Show" entry (the 2000 UK one), which the UK folder already
  uses. Re-matching the US reboot forces it onto that same GUID and the two
  auto-merge — and because both have an S01E01 with *different* content, the six UK
  episodes would be swallowed as alternate "versions" of the US episodes. TVDb
  models them as separate series; Plex does not. This is a permanent exception, not
  unfinished cleanup.
- Same-GUID items in one library auto-merge. That is how `Kingdom of Plants` and
  `Kingdom of Plants 3D` collapsed into one entry; fix is
  `PUT /library/metadata/<rk>/split`. Note a **locked title propagates to both
  halves** of a split, so re-title afterwards — Plex will not re-derive it from the
  folder name while the field is locked.

## Discord bots

Two bots, deliberately different in origin:

- **audiobot** (`infra/audiobot/`, our own Python/discord.py code, built via
  `build: ./audiobot`): `/audiobooks` mints or re-uses a Wizarr invitation and replies
  ephemerally. Wizarr owns accounts/onboarding; the bot never touches Audiobookshelf or
  passwords. Details that matter:
  - Channel guard: the command only works in `DISCORD_CHANNEL_ID`
    (`AUDIOBOT_CHANNEL_ID` in `.env`); unset/`0` **disables** the restriction entirely.
  - State: `/data/invites.json` (host: `/var/lib/plexmediaserver/.config/audiobot`)
    maps Discord user → issued invite. An empty/whitespace file is tolerated (starts
    fresh); corrupt JSON is a deliberate hard-fail, so don't "fix" that by starting
    empty. To reset for testing, `rm` the file or write `{}`.
  - Runs with `Intents.none()` — the "Guilds intent seems to be disabled" warning at
    startup is expected. Wizarr only accepts `EXPIRES_IN_DAYS` of 1, 7, or 30.
  - Deploys need `docker compose up -d --build audiobot` — it's a locally built image,
    so watchtower never updates it and a plain `up -d` keeps running stale code.
- **doplarr** (`ghcr.io/activexray/doplarr_rs`, third-party): `/request movie` and
  `/request series` slash commands that file requests through Seerr. Configured solely
  by `infra/doplarr/config.toml`, mounted read-only at `/config.toml`; secrets enter
  via `${VAR}` env substitution (an unset referenced var is a startup error, i.e.
  crash-loop until `.env` is complete). It talks to Seerr as `http://seerr:5055` on the
  compose default network. Requesters must have their Discord User ID linked in their
  Seerr profile, or `fallback_user_id` must be set.

Channel restriction convention: Discord-side per-command overrides (Server Settings →
Integrations → bot → Channels) control visibility/execution for both bots; audiobot
additionally enforces in code. doplarr has no in-config channel option — Discord-side
is the only layer, and that's fine.

## Nginx / edge

- Everything is fronted by **Cloudflare**: nginx listens only on `172.20.20.250:443`
  with a Cloudflare origin cert (`CF_cpam.tv.pem`), and `cloudflare.ips` restores real
  client IPs (`$http_cf_connecting_ip` is used as `X-Real-IP` in proxy blocks).
- **Only Cloudflare can reach nginx** — `firewall/cpam-edge.sh` loads one nftables
  table (`inet cpam_edge`) that drops 80/443 on `eno1` unless the source is a
  Cloudflare range or a private address (LAN, the routed `10.x` subnets, docker).
  The router forwards 443 for every source, so before this a direct hit on the
  public IP got the origin cert, and — worse — skipped Cloudflare Access: the
  `manage.cpam.tv` / `*.opert.org` guards only test that `Cf-Access-Jwt-Assertion`
  is non-empty, which anyone can send. Those guards are safe *only because* of
  this table. The ranges come from `conf-available/cloudflare.ips` (one list;
  `update-cloudflare-ips.sh` re-runs the script after a change), loaded at boot by
  `cpam-edge.service` (symlinked into `/etc/systemd/system/`). `--list` shows the
  table and checks the sets against the file, `--dry-run` validates, `--remove`
  opens the ports again. **Never load it through `/etc/nftables.conf` /
  `nftables.service`** — that file begins with `flush ruleset` and would wipe
  Docker's and fail2ban's tables. Policy is accept and only those two ports are
  filtered, so Plex, Docker and the LAN are untouched. Residual gap: a request
  relayed through someone else's Cloudflare zone still arrives from a Cloudflare
  IP; closing that needs Authenticated Origin Pulls or real JWT validation.
- The first block in `sites-available/cpam.tv` is a `default_server` with
  `ssl_reject_handshake on`: an unknown or missing SNI gets a TLS alert and no
  certificate, instead of falling through to the first vhost. Keep it first-class
  — do not give another block `default_server`.
- **Nothing listens on 80** and the router no longer forwards it. The distro's
  `/etc/nginx/conf.d/default.conf` (stock welcome page) is renamed
  `default.conf.disabled`; a package upgrade may put it back.
- **SSH from outside goes through a Cloudflare Tunnel, not a port.** The
  `cloudflared` service on the host (dashboard-managed tunnel `cpam-ssh`, token in
  the systemd unit, not in this repo) publishes `ssh.cpam.tv` →
  `ssh://localhost:22`, gated by a Cloudflare Access application that allows one
  identity. Clients need `cloudflared` as a proxy command
  (`cloudflared access ssh --hostname ssh.cpam.tv`; PuTTY: proxy type Local).
  Tunnel logins show in sshd's log as coming from `127.0.0.1`. `cpam-edge.sh`
  drops 22 on `eno1` except from private addresses, so a direct `ssh
  172.20.20.250` from the LAN is the break-glass path if Cloudflare or
  `cloudflared` is down — there is no other way in from outside. Existing
  sessions are exempt (`ct state established`), so reloading the table never cuts
  off the shell that ran it. sshd hardening lives in
  `/etc/ssh/sshd_config.d/10-cpam.conf` (no root login, no X11, 3 auth tries).
- **Public ports are 443 and 44528 only.** Plex's remote-access port is
  44528 on the router, mapped to 32400 here (`ManualPortMappingPort`); the
  internal port is unchanged. If plex.tv keeps advertising an old port after a
  change (`/myplex/account` shows `mappingState="waiting"`), re-`PUT` the pref to
  make it re-publish. External checks have to run from another host (unitmonkey)
  — hairpin NAT does not work from this box.
- Every server block starts with `include /etc/nginx/conf.d/common.include;`
  (TLS, security headers, error pages). Follow that pattern for new subdomains.
- Repo path is `conf-available/` but includes are referenced at
  `/etc/nginx/conf.d/` on the server — keep the include paths as written. The naming
  matters: `conf.d/*.conf` is auto-included at **http** level, while the `.include`
  files are pulled in explicitly by each server block. `ai-blocklist.conf` must keep
  its `.conf` extension (it defines an http-level `map`); the includes must not gain
  one, or they'd be loaded twice and fail.
- `common.include` ends every request through a **scraper guard**:
  `if ($ai_scraper) { return 403; }`, where `$ai_scraper` is a `map` over
  `$http_user_agent` in `ai-blocklist.conf` (AI crawlers, plus empty UAs and the
  default UAs of curl / python-requests / Go-http-client / axios / node-fetch).
  It applies to every vhost. When testing a vhost from the server, pass a browser
  UA (`curl -A 'Mozilla/5.0 ...'`) — otherwise you get a 403 from this guard and it
  looks like the block you just wrote is broken. The file also defines a
  `log_format ai_block` that nothing currently references.
- `theme-park.include` applies theme-park.dev CSS via `sub_filter` using the `$app`
  variable; currently commented out in most blocks but the `set $app ...` lines are
  kept so it can be re-enabled.

### Subdomain map

| Host | Backend |
|---|---|
| plex.cpam.tv | redirect to app.plex.tv |
| dash.cpam.tv | Organizr (php-fpm) + `/plex/` proxy to :32400 |
| sonarr / radarr / pre / lidarr | :8989 / :7878 / :7879 / :8686 |
| audio.cpam.tv | Listenarr :4545 |
| listen.cpam.tv | Audiobookshelf :13378 (loopback) |
| requests.cpam.tv | Seerr :5055 |
| sabnzbd / tautulli / wrapped | :8080 / :8181 / :8282 |
| invite.cpam.tv | Wizarr :5690 |
| manage.cpam.tv | Maintainerr :6246 (loopback, fronted by Cloudflare Access) |
| pods.cpam.tv | dir2cast podcast feed (php7.4, basic auth) |

## Conventions

- Shell scripts are plain bash; `syncclouds.sh` is the style reference (strict mode,
  `log()` helper, `--dry-run`/`--list` flags). `autoclean.sh` is third-party
  (Louwrentius) — keep its structure when patching rather than rewriting.
- Secrets never go in this repo: no passphrases, tokens, `.env`, or encfs XML config.
  The encfs ciphertext directory names in `syncclouds.sh` are fine to commit.
- Commit messages are short and lower-case, matching existing history.
- Line endings are LF everywhere, enforced by `.gitattributes` (`* text=auto eol=lf`) —
  the server is Linux and CRLF breaks shell scripts. The Windows-side editor may
  CRLF the working tree; git normalizes on commit, so don't hand-convert.
