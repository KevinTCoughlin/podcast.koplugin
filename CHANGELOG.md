# Changelog

## Unreleased

### Added
- `feed/xml.lua`: a pull parser for XML, emitting events rather than building a
  tree, so a multi-megabyte feed is processed in bounded memory.
- `feed/parser.lua`: RSS 2.0 and Atom → channel and episodes. Keeps only items
  with an audio enclosure, falls back to `media:content`, and sniffs the
  extension when a publisher mislabels the MIME type.
- `feed/datetime.lua`: RFC 822 and RFC 3339 dates using timezone-independent
  civil-date arithmetic, plus iTunes duration parsing.
- `library.lua`: subscriptions and per-episode state (played, position,
  downloaded) that survives a feed refresh, persisted as a Lua literal.
- `net/fetch.lua`: feed retrieval and resumable episode download, including
  detecting a server that ignores `Range`.
- `bin/kopod` development harness, and 68 tests with no external dependencies.
- `koaudio` vendored from shoutkit.koplugin via `git subtree`.

- KOReader UI: Tools → Podcasts. Subscriptions list with add-by-URL,
  refresh-all and unsubscribe; episode list showing download state, position
  and show notes; now-playing with ±30 s seek and position persistence. Feeds
  and downloads run in a dismissable subprocess, and cancelling a download
  leaves the partial file it resumes from.
- `tools/emulator.sh`: loads the plugin into a real KOReader release build and
  drives its widgets headless (18 checks), plus `tools/install-kobo.sh`.

- Polite feed fetching, per https://kevincox.ca/2022/05/06/rss-feed-best-practices/:
  - Conditional requests. Refresh-all and `kopod refresh` send the stored
    `ETag`/`Last-Modified` as `If-None-Match`/`If-Modified-Since`; a 304 keeps
    the subscription as it was without downloading or parsing the feed.
  - Redirects on the luasocket path, which could not follow http → https.
    Both paths follow up to 10 hops, and when every hop is permanent (301/308)
    the subscription moves to the new URL, episode state included.
  - Relative enclosure, link and artwork URLs are resolved against the feed
    URL and Atom `xml:base` (`feed/url.lua`, an RFC 3986 resolver).
  - Adding a show's web page finds the feed it advertises with
    `<link rel="alternate" type="application/rss+xml">` (or Atom).
  - `content:encoded` and Atom `content` are used as show notes when richer
    than the description, and a future publication date is clamped to now.
  - The episode list is cached (`net/feedcache.lua`, in KOReader's
    `cache/podcast-feeds`). Within the feed's `Cache-Control: max-age`
    (capped at a day) opening a show makes no request and does not wake the
    Wi-Fi; after it, the request is conditional and a 304 reuses the cached
    body. `no-store` and responses with no validators or max-age are not kept,
    and only subscribed feeds stay in the cache.

- OPML import and export (Tools → Podcasts → Import OPML / Export OPML, and
  `kopod import` / `kopod export`). Import picks a file with KOReader's file
  chooser and subscribes without fetching anything; each show keeps the title
  the file gave it until the next refresh. It finds feeds in nested outlines,
  takes `xmlUrl` in any letter case or `url` on a feed outline (never on a
  `link` or `include`), undoes `feed://`, `itpc://` and `pcast://`, reads files
  with a byte order mark, UTF-16 or a Latin-1 declaration, and skips a feed
  already subscribed or listed twice, http and https alike. Export writes
  `podcasts.opml` into a chosen folder, asking before it replaces one.
- Retention (Tools → Podcasts → Auto-delete downloads, and `kopod retention`
  / `kopod clean`). Off by default. When on, each subscribed show keeps its
  latest N downloads (by download time, so an old episode just downloaded is
  not the first to go), and played episodes are deleted D days after they
  were marked played. The episode playing is never deleted; a partly played
  one goes only when it is the oldest download of a show over its cap; a
  download in progress is not counted; unsubscribed shows are left alone; and
  nothing outside the download folder is deleted, whatever the library file
  says. Sweeps run after a download, after Refresh all, when the podcast list
  opens and from "Clean up now", and need no network. Episode state now
  records when an episode was marked played, and a download's title.
- Transcripts (`<podcast:transcript>`, `feed/transcript.lua`). The parser
  picks one per episode, preferring SRT or WebVTT, then HTML, then JSON, then
  plain text. It is downloaded with the episode (a failure does not fail the
  download) and kept beside the audio as WebVTT when it has timings and as
  text when it does not, so JSON and HTML are parsed once, in the download's
  subprocess. Now playing shows the line being spoken, in the repaint the
  position already causes, and a Transcript button on now playing and on the
  episode opens the whole transcript in KOReader's TextViewer, fetching it
  first if need be. Defensive throughout: 4 MB download cap (enforced while
  streaming, not after), 20,000 cues of at most 1,000 bytes, timestamps under
  a hundred hours, bounded JSON nesting, valid UTF-8, and the declared type
  overruled when the content says otherwise. Deleting a download, by hand or
  by retention, deletes its transcript. `kopod transcript` prints one.
- Auto-refresh on connect (Tools → Podcasts → Auto-refresh on connect, and
  `kopod autorefresh` / `kopod new`). Off by default. When on, KOReader's
  `NetworkConnected` event, from whatever brought the Wi-Fi up, starts a
  refresh at most every N hours (default 6, counted from the last refresh
  that reached a feed; a clock that went backwards counts as due). It runs
  in a background subprocess (`background.lua`) that shows nothing and
  captures no taps, goes through the episode cache so a fresh feed costs no
  request and a stale one a conditional one, and parses each feed only as
  far as it needs. New episodes, up to N per show (default 3), are listed
  under **New episodes**, with "Mark all as seen" and "Remove from new
  episodes"; the podcast list shows "N new" per show, and a small
  notification says how many were found. A show's first refresh only records
  what it has, so turning this on does not list a back catalogue; played
  episodes drop off the list, and the list follows a permanent redirect and
  goes with an unsubscribe.
- Download queue (Tools → Podcasts → Download queue, "Download on next
  connect" on an episode, and `kopod queue`). Queued episodes download one at
  a time, in order, when KOReader reports the network came up (and at once
  if it is already up), each in a background subprocess with its transcript.
  The queue is saved with the library and checked entry by entry when read
  back; it can be reordered (to top, up, down) and cancelled, and cancelling
  the download in progress keeps its partial file. A failed download is
  retried on the next run, up to five attempts, after which it waits for
  "Retry"; a failure that still got part of the file does not count, and
  the Wi-Fi going down stops the run without counting either. The list
  shows the download in progress as it grows, from the size of the file on
  disk, repainting at most every five seconds. Retention never deletes a
  queued episode, nor one the current run downloaded until the run ends,
  and sweeps once when the run ends. Downloading an episode by hand takes
  it out of the queue.
- Chapters. `<podcast:chapters>` (the JSON chapters format) is downloaded
  with the episode, by hand, from the queue and with `kopod download`; when a
  feed has none, or it cannot be fetched, the chapter frames (ID3v2.3/2.4
  CHAP and CTOC) of the downloaded MP3 are read instead. Either way one small
  `<episode>.chapters.json` is kept beside the audio and deleted with it.
  Now playing shows "Chapter 3/12: Title", in the repaint the position
  already causes, and "« Chapter" / "Chapter »" buttons that seek to the
  chapter's start ("«" goes to the chapter before when pressed within three
  seconds of a start). The buttons are hidden when the backend cannot seek
  (ALSA) or for a stream. Chapters marked `"toc": false` are left out, as
  the format says. Bounded: a 1 MB document, 1000 chapters, 200-byte titles;
  an ID3 tag is read frame header by frame header, skipping cover art and
  other frames without reading them, at most 2 MB in all. `kopod chapters`
  lists them.
- Search by show name (Tools → Podcasts → Search for a podcast, typing a
  name into "Add a podcast", and `kopod search`), through Apple's iTunes
  Search API, which needs no key (`net/directory.lua`, `ui/search.lua`). The
  search runs in a dismissable subprocess; results are rows of title,
  author, genre and episode count, with no artwork; tapping one confirms and
  subscribes through the usual path, and a show already subscribed says so.
  No results, a rate limit (403 or 429: the API allows about 20 calls a
  minute) and an answer that cannot be read each get their own message. The
  answer is capped at 1 MB and read with the bounded JSON decoder; only
  results with an http(s) feed URL are kept, cleaned as OPML titles are, one
  per feed, at most 50.
- A scrubber on now playing (`ui/scrubber.lua`, `scrub.lua`): a progress bar
  under the position, with chapter starts marked on it. Tapping it seeks to
  that point, and a tap within 1 % of the bar of a chapter mark lands on the
  chapter's start; holding it opens a "Go to" dialog that takes `1:02:03`,
  `62:03`, a bare number of minutes or a percentage. It never seeks to the
  very end, says when a typed time is past it, and now playing stops
  repainting while the dialog is open so it is not covered. The ±30 s
  buttons stay. Like the chapter buttons, the bar is left out where the
  backend cannot seek (ALSA), for a stream, and while the length is unknown.
  `kopod play` and `kopod resume` take `--from` in the same forms.
- Playback speed, 0.8× to 2× with the pitch kept (`speed.lua`). Now playing
  has Speed − and Speed + (0.1× steps) and a button showing the speed that
  opens every step, "Default (1×)" and "Make 1.5× the default"; away from 1×
  it shows the time left at that speed. Each show remembers its speed, on its
  subscription, so it follows a permanent redirect and goes with an
  unsubscribe; other shows play at Tools → Podcasts → Default playback speed.
  An episode starts at its speed rather than switching after a second at 1×.
  A saved speed that is not a number between 0.8 and 2 reads as unset. The
  control is shown only where the backend can change speed (mpv today), never
  for a stream. `kopod play --speed 1.5` (or `150%`) for one run, and
  `kopod speed` to see or set a show's speed and the default.
- Sleep timer on now playing (`sleeptimer.lua`): 15, 30, 45, 60 or 90
  minutes, the end of the chapter (for an episode with chapters) or the end
  of the episode. Minutes are wall time, so 30 minutes at 1.5× is still 30
  minutes; the end of a chapter or episode is the media time to it divided by
  the speed, and follows a speed change or a seek into another chapter.
  Paused time does not count: the minutes stop at a pause and run again on
  resume, and a timer set while paused starts on resume. The last minute
  fades out where the backend has live volume (mpv); elsewhere the chooser
  says it will just stop. When it fires the position is saved, playback
  stops, the volume is put back, and a message says so. Stop, Stop playback
  and the end of the episode cancel it; another episode keeps a timer of
  minutes but not an end-of-chapter or end-of-episode one. It belongs to
  `listening.lua`, so it runs on with now playing closed and a book open; the
  background tick comes early when the timer is due. `sleep` fuzz target, and
  emulator steps that use the chooser on the real widgets and let an
  end-of-chapter timer at 1.5× stop playback in the reader.
- Up next (`upnext.lua`, `ui/upnext.lua`). An episode's actions offer "Play
  next" and "Add to up next" (or "Remove from up next"), and its row says
  "up next N". When the episode playing runs to its end it is marked played
  and taken out, and the first episode up next that can play now starts from
  its saved place: a download, or a stream with the network up (an
  Audiobookshelf one with its sign-in); offline, those not downloaded are
  skipped and stay. With now playing closed it starts behind a small
  notification, leaving the page alone, and the background tick comes every
  quarter second in the episode's last moments so the gap is under half a
  second; with now playing open, now playing opens for it. "The end" is
  playback that stopped on its own (mpv's end-of-file, or a book's last
  file) within a minute of a known length (`UpNext.ran_to_end`): a stop by
  hand, an error with a message, a stream that drops early and the sleep
  timer never advance, and a sleep timer set to the end of the chapter or
  episode holds the end in either order; a timer of minutes runs on into the
  next episode. Now playing shows "Up next: <title> (+N)" and an "Up next »"
  row that skips to it, keeping this one's place unplayed. Tools → Podcasts →
  Up next lists them to play now, move or remove, or clear (asking first).
  At most 50, saved in the library file and checked entry by entry when read
  back, so a missing, corrupt or hand-edited file reads as an empty or
  shorter list. Starting an episode any other way takes it out. `upnext`
  fuzz target (stored lists through mutated library text, random edits,
  round trips, and the end decision), specs for the list, the file, the end
  decision and playback across screens on a fake clock, and an emulator step
  through the real episode actions, list, now playing and notification.
- Audiobookshelf as a second source of episodes (Tools → Podcasts →
  Audiobookshelf, `abs/`, `ui/abs.lua`, and `kopod abs`). Connect asks for
  the server's address, then a username and password; the password is sent
  once and never kept, and what is kept is the access and refresh tokens
  (Audiobookshelf 2.26+; the single non-expiring token of an older server
  otherwise), in `podcast-abs.lua` beside the settings, mode 0600. An access
  token about to expire is refreshed before a request, and a 401 refreshes
  and retries once; a refused refresh token signs out. https anywhere; plain
  http only for a local address (private, link-local, loopback, tailnet,
  `.local`, `.lan`, single-label names), after a warning, and refused for
  anything else. Browse lists the server's podcast libraries (straight to the
  shows when there is one), their shows a page at a time, and a show's
  episodes newest first, in the usual episode list, titled "Audiobookshelf
  · …"; none of it becomes a subscription, so refresh, auto-refresh and
  auto-delete leave it alone. Play streams from the server with the token as
  an `Authorization` header; Download queues the episode's
  `/file/<ino>/download` URL (which respects the account's download
  permission) and the queue asks for the header just before each download,
  only ever for a URL on the signed-in server. The token never reaches a
  command line, a log, the library file or a status file: KOReader's
  luasocket keeps it in memory, the CLI's curl reads requests from a 0600
  config file (`-K`) and download headers from a 0600 file (`-H @file`), a
  download with a sign-in follows no redirect, and mpv reads it from a 0600
  include file deleted as soon as mpv reports in. Every reply is checked
  field by field (plain ids only in paths, clean titles, finite numbers,
  episodes without audio on the server left out). Audiobook libraries are
  skipped: podcasts only for now. `abs` fuzz target; `abs_spec` against a
  mock server; emulator steps behind `PODCAST_SMOKE_ABS_URL`, with a check
  that the tokens are in no other file and the password in none.
- Audiobookshelf listening progress, both ways (`abs/progress.lua`,
  `abs/sync.lua`). Opening a show reads the server's places for its episodes
  with the episodes, and Play reads the episode's once more first (tap to
  skip); a newer place there is taken. The place here goes to
  `PATCH /api/me/progress/<item>/<episode>` on a pause, a stop and when the
  sleep timer stops playback (`listening.lua`'s new `on_sync`), on
  connecting, and at most once a minute in between while it plays; Mark
  played and unplayed go too (an unplayed episode is unfinished on the
  server first, since that resets the server's place). Every change is
  queued in the library file (`abs_progress`, one entry per episode, the
  latest winning, at most 500), so places saved offline go at the next
  connection; an entry leaves the queue once the server has it or has said
  it never will (404, 403, 400), and stays on a network or server error or a
  lost sign-in. Sending runs in a background subprocess, one at a time; a
  place noted while one runs stays for the next. The newer `lastUpdate`
  wins, compared against when the place changed here only when both sides
  moved since they last agreed (each episode keeps the server's
  `lastUpdate` from then), so a reader with a wrong clock keeps a place it
  just saved. The episode playing never jumps to the server's place. The
  Audiobookshelf menu has **Send listening progress now (N waiting)**, and
  `kopod abs` has `progress`, `played`, `unplayed` and `sync`; `play` and
  `resume` read the server's place first and send at the end.
  `Library:set_position` and `set_played` call `library.on_progress`.
  `abs_progress_spec` against a mock server that keeps progress as
  Audiobookshelf does; `abs_progress` fuzz target; emulator steps for the
  offline queue, the background send, and the pull on opening and on Play.
- Audiobookshelf audiobook libraries (`abs/client.lua`, `abs/books.lua`,
  `ui/abs.lua`). Book libraries are listed beside podcast ones and open on
  three lists from one read of the library: by title, by author, and by
  series in series order. A book is one "episode" whose guid is its item id
  (`Client.is_book`), so the episode list, Play, Download, the queue, now
  playing, the speed and the sleep timer take it unchanged; its show notes
  are its detail (author, narrator, series, length, files, description,
  chapters). Audiobookshelf's chapters come with the book (`chapter_list`),
  are kept beside a download, and are what now playing shows. A file
  without a usable length, or a book longer than 1000 hours, is refused
  rather than played with every later position wrong.
- Books of several files play as one (`timeline.lua`, `multitrack.lua`).
  The player's backend is wrapped once (`Listening:_new_player`): an item
  with `tracks` opens the file holding `item.start` at the right offset,
  moves on when a file ends (only near its end: a stream cut short is an
  error, and the place is kept), and reports one position and length, so
  the resume point, the scrubber, chapters, the sleep timer and progress
  sync need no change. Seeks and ±30 s cross files; a seek into a newly
  opened file waits until it plays, and the position says the target
  meanwhile, so the start of a file is never saved as the place. Each file
  asks for fresh headers as it opens (`item.headers_for`), since a book can
  outlast a token. Everything without `tracks` goes straight through.
- The download queue downloads a book of several files one file per step
  (`Library:track_paths`, `tracks_done`), each with fresh headers, resuming
  at the file it was on; the book is downloaded once every file is
  (`Library:track_files`), Delete download removes them all, and the row
  shows the whole book's bytes. `Library.slim_episode` keeps `tracks`,
  `chapter_list` and a single file's `ext` (so a one-file .m4b is saved as
  one). Retention still never touches Audiobookshelf downloads.
- Book progress both ways at `/api/me/progress/<item id>` (no episode id;
  the server's has a null `episodeId`): pulled for the whole library when
  a book list opens (`Progress.fetch_books`), on opening a book and on Play,
  sent and queued offline exactly as for podcast episodes.
- `kopod abs` has `books`, `book`, `listen`, `fetch` and `book-progress`;
  `libraries` lists book libraries. `abs_books_spec` (fixtures cut from
  Audiobookshelf 2.39.0's replies for a two-file book in a series and a
  one-file .m4b with chapters; downloads, retention, and sync conflicts and
  offline queueing for a book), `timeline_spec` (the place ↔ file mapping,
  with a seeded property test over random file lengths, and the wrapper
  against a scripted mpv-like backend), an `abs_books` fuzz target, and
  emulator steps behind `PODCAST_SMOKE_ABS_BOOKS_URL`.
- `Fetch:download` takes `opts.headers`, kept off curl's command line, with
  redirects off when there are any.
- `koaudio` (changed here first; see "Not yet"): `item.headers` on the mpv
  backend (`capabilities.headers`), passed as `http-header-fields` in a 0600
  file given with `--include`, never on the command line; and
  `Util.write_private`.
- `koaudio` (changed here first; see "Not yet"): a `speed` capability.
  `Player:set_speed(rate)` (clamped to 0.25–4, remembered for the next
  `play()` like the volume, refused for a live stream and where the backend
  does not declare `capabilities.speed`) and `Player:can_change_speed()`;
  `play()` passes `opts.speed` to the backend, always 1 for a stream. mpv
  starts at the rate with `--speed` and `--audio-pitch-correction=yes`, takes
  a `speed` command and writes `speed=` to its status file; the null backend
  records it. The GStreamer, ALSA and Android backends say why they do not
  have it yet.
- `Fetch:download` takes `max_bytes`, and stops a transfer that outgrows it.
- `spec/fuzz.lua`, a seeded fuzz harness for the XML pull parser, the feed
  parser, OPML, transcripts, chapters (JSON and ID3), retention,
  auto-refresh, the saved download queue, up next, the scrubber, playback speed, the
  sleep timer and directory search (`just fuzz`, or
  `luajit tools/fuzz.lua`); a short slice runs with the tests.

### Changed
- Starting an episode (download or stream, the show's speed, the resume
  seek) moved from the episode list into `playback.lua`, so up next starts
  one exactly as a tap does. The resume seek is dropped if another episode
  has replaced it before the file opened.
- An episode that plays to its end is marked played whatever its feed says
  its length is; before, one with no length in its feed never was.
- Now playing saves the position every 15 seconds of the episode played
  rather than every 15 ticks of the clock, so a faster speed saves no less
  of the episode, a paused episode no longer rewrites the library every 15
  seconds, and a seek is saved at the next tick. "« Chapter" goes to the
  chapter before within three seconds *heard* of a chapter's start, which is
  4.5 s of the episode at 1.5×.
- The Download button on an episode goes through the download queue's
  background runner instead of Trapper's modal subprocess. With the network
  up it puts the episode first and starts the run at once; offline it reads
  "Download on next connect" and queues the episode. The episode list
  repaints every five seconds while the queue downloads, when a row has
  changed, showing "downloading, 42% of 28.1 MB", so the download no longer
  blocks the list or shows no progress. "Cancel download" stops it and keeps
  the partial file; a failure is retried on the next connection, as for any
  queued episode. `Queue.download_now` puts an episode first and clears its
  failures.
- Every plugin instance (the file manager's, and each document's) shares one
  library object, so work that finishes in the background after the instance
  that started it has closed cannot be overwritten by a stale copy.
- `feed/xml.lua` no longer ends a tag at a `>` inside a quoted attribute value,
  which is legal XML: `<outline text="Before > After" xmlUrl="…"/>` lost its
  feed. A quote a broken document leaves open still ends at the first `>`.
- Episode state is keyed by feed URL and guid, since a guid is only unique
  within its feed. Existing guid-only state migrates to the first feed that
  asks for it. Download file names gain a short per-feed prefix.

### Fixed
- A feed that repeats a guid (a rerun, a copied item) no longer has two
  episodes sharing one played mark, resume point, queue entry and download
  file, where the second played the first's audio. Each repeat gets its own
  guid as podr-service#734 and podr#232 name them: `guid#` and the first 12
  hex digits of the SHA-256 of its audio URL, plus `-2`, `-3` for identical
  copies. The first keeps its guid, so no saved state moves, and a repeat's
  name depends only on the items before it, so new episodes never change it.
  `feed/sha256.lua`, checked against `sha256sum`.
- A permanent redirect now takes the download queue and up next along: their
  entries kept the old URL, so a queued download was recorded where the
  episode list no longer looked, and up next lost its marks. Episode tables
  made before the move (the episode playing, a download running) follow it
  for the session (`Library:current_feed_url`), rather than recreating state
  under the old URL. When both URLs had state for an episode, played now
  beats unplayed and the later place wins, where the new URL's used to win
  outright, and a download only the old URL recorded is kept.
- A library file that does not load (cut short, empty after a power cut,
  broken by hand) is set aside as `podcast.lua.corrupt`, and the copy the
  last save kept (`podcast.lua.old`) is read instead. It used to read as an
  empty library, which the next save wrote over the real one. Values of the
  wrong type (a subscription list that is a string) no longer raise on every
  open, and the file runs with nothing to call.
- Two processes saving one file at once (two subprocesses writing the feed
  cache) shared a temporary file: one's rename failed, and the feed cache
  then deleted that feed's body. Each process now writes its own.
- Resuming a download whose file was already complete got a 416 from the
  server, which KOReader's transport reported as a failure on every attempt
  until the queue gave up. It is the download done, as curl reads it, unless
  the server's length disagrees, when the file starts over. A full disk is
  now an error ("cannot write the file: ...") rather than a complete
  download with its end missing, and an empty 200 is an error as it is
  through curl.
- Bounded feeds: `Fetch:get` stops at 32 MB (`Fetch.MAX_FEED_BYTES`) and a
  parse at 10,000 episodes (`Parser.MAX_EPISODES`). 32 MB of bare `<item>`s
  took a gigabyte of Lua tables to parse.
- Feeds in Latin-1 or Windows-1252 are converted to UTF-8 (one that declares
  Latin-1 but is valid UTF-8 is left alone), and UTF-16 ones are read from
  their byte order mark; they used to give broken titles or no feed at all.
  A character reference to a surrogate (`&#xD800;`) now gives U+FFFD, not
  invalid UTF-8.
- Dates: a weekday spelt out ("Tuesday,") or without its comma, and RFC 822's
  two-digit years, parse; a time like 25:99:99 and an offset past +14:00 no
  longer shift an episode by hours or days; an ISO fraction written with a
  comma keeps the offset after it.
- New fuzz targets `guids`, `dates` and `redirects`, and seeded properties:
  repeat guids stay unique and stable as episodes are added, capped or not,
  and dates in every spelling round-trip.
- Now playing no longer shows "Playback stopped: " with nothing after it when
  an episode ends: mpv reports the end of a file as an error with no message,
  which now closes the screen quietly.
- The background tick no longer writes the position of an episode that has
  ended over its played mark.
- koaudio's `Util.runtime_dir` put the player's status, command and log
  files in the working directory whenever `SHOUTKIT_RUNTIME_DIR` was unset
  (an `ipairs` over a list starting with nil stops at once), rather than in
  `XDG_RUNTIME_DIR`, `TMPDIR` or `/tmp` as it meant to.
- Opening a book no longer stops the episode. KOReader builds a plugin
  instance per screen and closes the old one as it goes; the player belonged
  to the file manager's instance, which stopped it on `CloseWidget` as the
  book opened, and the reader's menu showed Now playing greyed out. Confirmed
  in the emulator with a silenced mpv playing a local MP3: the mpv process
  was gone the moment the reader came up. The player, the episode playing,
  now playing and a background tick now belong to `listening.lua`, one per
  KOReader process and shared by every instance, so both screens have the
  same menu. Playback stops on Exit, Restart, PowerOff and Reboot, and on any
  `UIManager:quit()` (wrapped once, since the file manager's own exit sends
  no event), saving the position first; Stop playback in the menu saves it
  too. The background tick also keeps the position with now playing closed,
  by media time played, as now playing does while open.
  `just emulator-smoke` adds two KOReader runs that play across file manager,
  book, reader menu, book-to-book and suspend/resume switches, check the
  place is kept while reading, and check the backend is gone and the place
  saved after leaving by the Exit event and by closing the file manager.
- Retention could delete episodes a download-queue run had only just
  brought, before they were played: with more episodes of one show queued
  than "keep the latest N", the sweep at the end of the run deleted the
  oldest of them. A download that has not been started (not played, no
  saved position) is now *fresh* for a week after it was downloaded, and
  while fresh it is neither counted by the cap nor deleted. Starting it, or
  the week passing, makes it count like any other download. A download time
  more than a week in the future is not fresh, so a wrong clock cannot pin a
  file. The `retention` fuzz target checks that a fresh download is never
  deleted and that the cap deletes no more than it has to.

Found by fuzzing the parsers, the library and the vendored mpv control script.
- Download file names also carry a tag of the whole guid. Sanitising and
  truncating made "日本" and "中国", "ep/1" and "ep?1", and long guids sharing
  their last 96 bytes all name one file: the second download resumed onto the
  first's audio, and forgetting either deleted both. Finished downloads keep
  the path the library stored for them; forgetting one no longer deletes a
  file another episode still records as its own.
- Atom `type="xhtml"` content, summaries and titles, and inline HTML outside
  CDATA, are kept instead of being dropped at the first child element.
- Durations, enclosure lengths, episode and season numbers must be plain
  numbers: "nan" showed as "-9223372036854775808:…" and length="inf" as
  "inf MB". `&#1e5;` and `&#0x41;` are no longer decoded as characters.
- koaudio's mpv control script replaces control characters in status values,
  so an ICY title containing "\nstate=error" no longer flips the player state.
- Trimming, tag stripping, attribute parsing, feed discovery, URL resolution
  and `curl -D` header parsing are linear; whitespace runs, unclosed `<` or a
  long `=`-less attribute name each took seconds on 40k-character input.
- An HTTP error page could end up in an episode. The curl transport (the CLI
  harness and CI) saved a 404's page as the episode and called it a
  successful download; it now passes `--fail`. KOReader's own transport
  reported the error but left the page in the partial file, so the next
  attempt resumed after it and the episode was corrupt (and the queue would
  have counted it as progress); the page is now cut back off.
- The library file kept NaN and infinity as `nan` and `-inf`, which read back
  as nil at best and, for `-inf`, as an error that lost the whole file. They
  are now written as `0/0`, `1/0` and `-1/0`. Found by fuzzing auto-refresh.
- Found by the fuzz harness in `spec/fuzz.lua`: an enclosure length, episode
  or season number of a few hundred digits was infinite ("inf MB"), and an
  element name tens of thousands of characters long inside show notes took
  seconds to parse, as did an `itunes:duration` with a long run of digits
  ending in anything but a digit.

- Audiobookshelf books: the next file of a book started up to a background
  tick (5 s) after the last one ended when now playing was closed, and up to
  a second late with it open. The background tick now comes when the file
  playing can first end, then every 0.25 s until it has (`MultiTrack:next_wake`).
  Measured against Audiobookshelf 2.39.0 with mpv: from 3.56 s on average
  (4.74 s at worst) to 0.32 s (0.43 s) with now playing closed.
- Sibling sweep of podr#233/#234:
  - Private feeds' credentials stay off the screen: a token, password or
    key-like path segment in a feed or episode address (`?token=`,
    `user:pass@`, a UUID) is redacted, as podr's `redactUrl` does, in the
    show's long-press dialog, every error message (including GStreamer's,
    which quotes the tail of its log), the queue's saved last error and the
    log. A show subscribed with no title (an OPML entry without one) no
    longer stores its full address a second time as its title.
  - A player that hangs without an error (a host that takes the connection
    and sends nothing) is stopped after 90 s of opening or buffering with the
    position standing still; the place is kept and a message says so.
  - One row per show: an address that differs only in host case, a default
    port, a fragment or http/https is the show already subscribed, and a
    library file that lists a show twice reads as one.
  - Durations are plain seconds or an `[HH:]MM:SS` clock: "1:75:00", "1::2",
    ":30" and fractions before the last part are no longer lengths. Dates
    need a real day: Feb 30 and Apr 31 no longer roll into the next month.
  - A show's own speed follows a redirect made while an episode of it plays,
    and survives the show merging into one already subscribed at the new
    address.
- Found by a 35-minute soak against local fake feed and audio servers:
  - A download or refresh cancelled straight after it started (the queue
    moving on to the next episode and being stopped in the same moment) kept
    running: KOReader's `terminateSubProcess` kills the child's process group,
    which the child had not made yet. It downloaded on into the file the next
    run resumes, for minutes, and outlived KOReader's exit. The child is now
    killed as well as its group.
  - A refresh killed while writing the feed cache (the Wi-Fi going mid-write)
    left a temporary file there for good, a new name each time. Pruning the
    cache now removes those of writers that are gone.

### Not yet
- Only the mpv audio backend exists, so playback does not work on any e-reader.
  Everything else — subscribing, refreshing, downloading — does.
- The `koaudio` playback-speed change was made in this copy and has landed in
  shoutkit.koplugin, where `koaudio` is authored (shoutkit #7). It still has
  to be published from there (`just publish-koaudio`) before the next
  `just vendor-koaudio` here.
- Two more `koaudio` changes were made here and have to go to
  shoutkit.koplugin before the next `just vendor-koaudio`: the mpv
  backend's `item.headers` (with `Util.write_private`), and the
  `Util.runtime_dir` fix.
- Audiobookshelf books: no cover art; no ebooks; a book's files must each
  have a length on the server; seeking into another file while paused
  starts it playing; the move from one file to the next has a short gap
  while the backend restarts (about 0.06 s for mpv on a local server, on top
  of up to 0.25 s to see the end; see Fixed).
