# Roadmap

## v0.1 — the core, off-device ✅

- [x] `feed/xml.lua`: pull parser handling CDATA, entities, namespaces, comments
- [x] `feed/parser.lua`: RSS 2.0 + Atom → channel + episodes, audio enclosures
      only, `media:content` fallback, extension sniffing for mislabelled types
- [x] `feed/datetime.lua`: RFC 822 and RFC 3339, timezone-independent
- [x] `library.lua`: subscriptions and per-episode state that survives a refresh
- [x] `net/fetch.lua`: feed GET and resumable episode download
- [x] `bin/kopod` harness: subscribe → download → play → resume
- [x] 68 tests; verified against three real feeds up to 19.3 MB / 2983 episodes

## v0.2 — the KOReader surface ✅

Written after shoutkit.koplugin's UI was validated in the emulator, so the
`Menu` / `Trapper` / `NetworkMgr` patterns were only worked out once.

- [x] `_meta.lua` and `main.lua`: Tools → Podcasts
- [x] Subscriptions list, add-by-URL, refresh-all, unsubscribe
- [x] Episode list with download state, duration, position and show notes
- [x] Now-playing with ±30 s seek and position persistence
- [x] Feeds and downloads in a dismissable subprocess; cancelling a download
      leaves the partial file it resumes from
- [x] `just emulator-smoke`: 19 checks inside a real KOReader build, including
      a live feed and a real download through KOReader's own luasec
- [x] A real scrubber rather than ±30 s buttons: a bar under the position,
      tap to jump there (snapping to a chapter mark within 1 %), hold to type
      a time; chapter starts marked; only where the backend can seek. The
      ±30 s buttons stay for fine steps
- [x] Download queue and a "download on next connect" mode — an e-reader is
      usually offline when you decide you want an episode. One at a time in a
      background subprocess when the network comes up; saved with the
      library, reorderable and cancellable; failures retried up to five
      times; never thinned by retention while queued
- [x] Live download progress: the queue polls the file on disk. The Download
      button goes through the queue too: it starts at once when online
      (queues when not), in the background, and the episode list follows it

## v0.3 — the things that make it usable daily

- [x] Playback speed, 0.8×–2× with pitch kept. A `koaudio` capability
      (`capabilities.speed`, `Player:set_speed`), so the resampling stays in
      the backend: mpv has it (`--speed`, `audio-pitch-correction`);
      GStreamer has no control channel to send a rate on and ALSA takes
      fixed-rate PCM, so neither shows the control; Android's
      `setPlaybackParams` is noted in its stub for when that backend exists.
      Per show, with a default; positions stay in media time
- [x] Sleep timer. Counts wall time, since you fall asleep in real minutes;
      an "end of chapter" or "end of episode" option divides the media time
      left by the speed (`Speed.wall_seconds`). 15–90 minutes, end of
      chapter (with chapters) and end of episode; paused time does not
      count; fades the last minute only where the backend has live volume;
      saves the position and stops; cancelled by any stop. Lives in the
      process-wide `listening.lua`, so it fires with a book open
- [x] Up next. "Play next" and "Add to up next" on any episode; when the
      one playing runs to its end it is marked played and the first one
      that can play starts from its place (offline, the first downloaded
      one). Quietly behind the book with now playing closed; never on a
      stop or an end-of-chapter/episode sleep timer. Now playing names the
      next and skips to it; a list to play, reorder, remove or clear. Kept
      in the library file, checked entry by entry, at most 50
- [x] Retention: auto-delete played episodes, cap per-show storage. Off by
      default; keep the latest N per show, delete played after D days; never
      the playing episode, partly played only as the oldest past the cap, and
      a download not yet started is not counted for its first week, so a
      queue run bigger than the cap is not thinned before it is played
- [x] Auto-refresh on connect, with a per-show episode limit. Off by default;
      on KOReader's `NetworkConnected`, at most every N hours, in a background
      subprocess that shows nothing, through the episode cache; lists up to N
      new episodes per show under "New episodes"

## v0.4 — discovery

- [x] Search by show name rather than pasting a feed URL, through the
      iTunes Search API (no key; about 20 calls a minute). Plain rows of
      title, author, genre and episode count, no artwork; subscribing goes
      through the usual path. [Podcast Index](https://podcastindex.org/) would
      need a signed key and secret
- [x] OPML import and export, so moving in and out is not a trap. Import
      picks a file with KOReader's file chooser and fetches nothing; nested
      outlines, `xmlUrl`/`url`, entities, BOMs, UTF-16 and duplicates handled

## Later

- [x] Chapters (`podcast:chapters`, and ID3 chapter frames) — kept beside the
      episode like a transcript; now playing shows the chapter playing and,
      where the backend can seek, jumps to the previous or next one
- [x] Transcripts (`podcast:transcript`) — the one podcast feature an e-reader
      is genuinely *better* at than a phone. SRT/VTT, then HTML, then JSON;
      kept beside the episode, followed line by line on now playing, and
      readable whole in KOReader's text viewer
- [x] Audiobookshelf as an alternative source, for podcasts; it already manages podcast
      libraries server-side, and `absclient.lua` in audiobook.koplugin is prior art
  - [x] Connect: server address, then username and password for a token
        (access and refresh tokens, never the password, 0600 file); https,
        or http on the local network only, with a warning
  - [x] Browse the server's podcast libraries, shows and episodes, apart
        from the RSS subscriptions; play by streaming with the token as a
        header (off mpv's command line), or download through the queue
  - [x] Sync listening progress both ways (`/api/me/progress`): pulled on
        opening a show and on Play, sent on pause, stop, sleep and about once
        a minute, queued offline; the newer `lastUpdate` wins
  - [x] Audiobook libraries: listed beside the podcast ones; books by title,
        author and series (in series order); a book's detail with its
        chapters and length. A book of many files plays as one timeline
        (`multitrack.lua` wraps any backend, so none needs playlists),
        downloads a file at a time through the queue, and syncs its place at
        `/api/me/progress/<book>`, newest `lastUpdate` winning, queued
        offline. Chapters, speed and the sleep timer work as for episodes
- [ ] Publish to the `koreader-plugin` topic once a device backend works

## Explicitly not planned

- **Video podcasts.** Excluded at the parser.
- **Our own audio decoding.** That belongs in `koaudio`, shared with the radio
  plugin, not here.
