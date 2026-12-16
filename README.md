# podcast.koplugin

Podcast subscriptions, episode downloads and playback for
[KOReader](https://github.com/koreader/koreader).

KOReader has three RSS plugins and **none of them look at audio enclosures** —
which is the one thing that makes a feed a podcast feed.
[`newsdownloader.koplugin`](https://github.com/koreader/koreader/wiki/News-downloader)
renders items to HTML/EPUB and drops enclosures; a
[request for them](https://github.com/koreader/koreader/issues/3065) has been
open since 2017. `rssreader.koplugin` and `miniflux.koplugin` are text readers.
A GitHub search for a KOReader podcast plugin returns nothing. So: this.

> **Status: early, but it runs as a KOReader plugin.** Subscribe, refresh,
> browse episodes, download and play — all working and verified against a real
> KOReader build (`just emulator-smoke`, 19 checks including a live 2.1 MB feed
> and a real download through KOReader's own luasec). The gap is **audio
> backends**: only mpv is implemented, so on an actual e-reader everything
> except playback works. See [ROADMAP.md](ROADMAP.md).

## What works today

```console
$ bin/kopod add https://feeds.npr.org/510289/podcast.xml
subscribed: Planet Money

$ bin/kopod episodes 1 --limit 2
Planet Money

  1. The Domino’s Pizza Tracker Theory of Everything
     2026-09-18  ·  32:22  ·  30 MB
  2. How investing is getting riskier (Two Indicators)
     2026-09-16  ·  18:05  ·  17 MB  ·  downloaded  ·  at 0:13

$ bin/kopod resume 1 2 --seconds 8
playing local file
backend: mpv
[playing] 0:00 / 21:39
resumed at 0:13
[playing] 0:14 / 21:39
saved position: 0:19
```

Subscribe → refresh → list → download (resumable) → play from disk → position
tracked and persisted → resume where you stopped.

**Search for a podcast** (Tools → Podcasts) finds a show by name, so you need
not paste a feed URL; typing a name rather than a URL into **Add a podcast**
searches too. Results are plain rows of title, author, genre and episode
count, with no artwork to load. Tapping one asks, then subscribes the same way
a pasted URL does, which fetches the feed and checks it has audio.

```console
$ bin/kopod search planet money --limit 2
  1. Planet Money
     NPR  ·  Business  ·  712 episodes
     https://feeds.npr.org/510289/podcast.xml
  2. The Indicator from Planet Money
     NPR  ·  Business  ·  1170 episodes
     https://feeds.npr.org/510325/podcast.xml
$ bin/kopod search planet money --subscribe 1
```

The directory is Apple's [iTunes Search
API](https://performance-partners.apple.com/search-api), because it needs no
key or account and returns each show's RSS feed URL; Podcast Index needs a
signed key and secret in every request. Apple's documentation limits it to
**about 20 calls a minute** (subject to change); past that it refuses, and the
plugin says so and asks you to try again in a minute. One search is one call,
and nothing searches without being asked. Its terms are written for
promoting store content, and ask that results not be cached; the plugin keeps
nothing from a search except the feed you subscribe to, and shows no artwork
or previews. The specs and the emulator smoke test never call it: they answer
from a fake fetch or a stand-in server on 127.0.0.1.

Coming from another app? **Import OPML** (Tools → Podcasts) takes the export
every podcast app can write, picked with KOReader's own file chooser, and
**Export OPML** writes `podcasts.opml` into a folder you choose. Import fetches
nothing: each show keeps the name the file gave it until the next **Refresh
all**, so importing fifty shows does not hold the Wi-Fi on for minutes.

**Auto-delete downloads** (off by default) keeps an e-reader's few gigabytes
from filling up: keep the latest N downloads of each show, and delete played
episodes a set number of days after you finish them. The episode playing is
never deleted, and a partly played one only goes when it is the oldest
download of a show over its cap. A download you have not started yet does not
count toward the cap for its first week, so a download-queue run that brings
more episodes of a show than N keeps every one until you have had a chance to
play it; after that week it counts like any other, and starting it counts it
at once. The full policy is at the top of
[`retention.lua`](podcast.koplugin/retention.lua). It never deletes anything
outside the download folder.

```console
$ bin/kopod retention --on --keep 3 --played-days 7
$ bin/kopod clean --dry-run
would delete https://feeds.npr.org/510289/podcast.xml: How investing is getting riskier (cap)
```

**Transcripts** (`<podcast:transcript>`) come down with the episode, picking
SRT or WebVTT over HTML over JSON. A timed one is followed on the now-playing
screen: the line being spoken shows under the position, in the repaint the
position already causes, so it costs no extra e-ink refreshes. **Transcript**
(on the episode and on now playing) opens the whole thing in KOReader's text
viewer, a paragraph per speaker, each starting with its time — the viewer's
Find takes you to "[12:" — and fetches it first if the episode was not
downloaded with one.

```console
$ bin/kopod transcript 1 2 --at 754
Guest: and that is the whole trick, really.
```

**Chapters** come down with the episode too: the feed's
`<podcast:chapters>`, or else the chapter marks in the MP3 itself. Now
playing shows the chapter you are in, and **« Chapter** / **Chapter »** jump
between them where the audio backend can seek.

**Scrubbing**: now playing has a bar under the position. Tap it to jump to
that point; a tap within 1 % of a chapter mark lands on the chapter's start,
since a finger on e-ink is not that precise. Hold it to type a time instead:
`1:02:03`, `45` (minutes) or `50%`. The ±30 s buttons stay for fine steps.
The bar is only there where the audio backend can seek and the episode's
length is known, like the chapter buttons. A tap is one repaint, which is why
this is a bar to tap rather than a slider to drag; it is the same shape as
KOReader's own skim dialog.

```console
$ bin/kopod play 1 2 --from 23:45
```

**Playback speed**, from 0.8× to 2× with the pitch kept: now playing has
**Speed −**, **Speed +** (0.1× steps) and a button showing the speed, which
opens every step at once plus **Default** and **Make 1.5× the default**. Each
show remembers the speed you last chose for it; other shows play at the
default, set in Tools → Podcasts → **Default playback speed**. Away from 1×
the screen says how long is left at that speed ("1.5× · 16:40 left").
Everything else stays in the episode's own time, so the resume point,
chapters, transcript lines, the scrubber and the ±30 s steps mean the same at
any speed; the position is saved every 15 seconds *of the episode*, so a
faster speed loses no more on a crash and a paused one writes nothing. Only
the mpv backend can change speed today: the control is not shown on GStreamer
(no control channel) or ALSA, and the Android backend is not written yet.

**Sleep timer**: now playing's **Sleep timer** button offers 15, 30, 45, 60
or 90 minutes, **End of chapter** for an episode with chapters, and **End of
episode**. Minutes are real minutes whatever the speed; the end of a chapter
or episode comes after the episode time left divided by the speed, and moves
with a speed change or a seek. **Paused time does not count**: pause for a
phone call and the minutes wait. The last minute fades out where the backend
can change the volume as it plays (mpv); on GStreamer it just stops, and the
chooser says so. When it fires, your place is saved and playback stops, with
the book still open; **Stop** cancels it.

**Up next**: an episode's actions offer **Play next** and **Add to up
next** (then **Remove from up next**), for any show, Audiobookshelf ones and
books included, and the row says "up next 2". When the episode playing runs
to its end it is marked played and the first one up next starts from its
place. With the book open and now playing closed, nothing covers the page: a
small notification names the episode, and it starts within a moment of the
last one ending. With now playing open, it opens again for the next one.
Offline, it skips to the first episode that is downloaded, and those it
skipped stay where they are. A stop never moves on, and nor does a sleep
timer set to the end of the chapter or episode; a timer of minutes runs on
into the next episode. Now playing names what is next and has **Up next »**
to skip to it now, keeping this one's place. Tools → Podcasts → **Up next**
lists them, to play now, reorder or remove, or clear. Up to 50, kept in the
library file.

```console
$ bin/kopod speed 1 1.5            # remember 1.5× for show 1
$ bin/kopod speed --default 1.2
$ bin/kopod play 1 2 --speed 150%  # this run only
```

```console
$ bin/kopod chapters 1 2
  1.     0:00  Cold open
  2.     1:35  The interview
  3.    15:00  Listener mail
```

**Auto-refresh on connect** (off by default) refreshes your shows when the
Wi-Fi comes up for any reason, at most every few hours, and lists what is new
under **New episodes**, a few per show. It never turns the Wi-Fi on itself and
never puts anything over the page you are reading: the work runs in a
background subprocess, and a small notification says how many episodes are
new. Feeds go through the same episode cache as opening a show, so a feed
that is still fresh costs no request at all.

```console
$ bin/kopod autorefresh --on --every 6 --per-show 3
$ bin/kopod autorefresh run
refreshed 24, failed 0, new 3
  new: Planet Money: The Domino’s Pizza Tracker Theory of Everything
```

**Downloads run in the background, through one queue.** With the Wi-Fi on,
**Download** on an episode starts at once, first in line, and the episode list
shows it growing ("downloading, 42% of 28.1 MB") while you carry on; nothing
modal covers the list, and **Cancel download** keeps the partial file for
next time. Offline, the same button reads **Download on next connect** and
queues the episode instead of asking for the Wi-Fi, since an e-reader is
usually offline when you pick one. When the network next comes up the queue
downloads its episodes one at a time, in the background, with their
transcripts and chapters; **Download queue** shows each one growing, and
reorders or cancels them. A failed download is tried again on the next
connection, up to five times. Auto-delete never touches a queued episode.

```console
$ bin/kopod queue add 1 2
queued: How investing is getting riskier (Two Indicators)
$ bin/kopod queue run
downloaded: How investing is getting riskier (Two Indicators) (19.8 MB), with transcript
1 downloaded, 0 failed
```

**Audiobookshelf** (Tools → Podcasts → Audiobookshelf) is a second source,
beside your RSS subscriptions: if you run an
[Audiobookshelf](https://www.audiobookshelf.org/) server, its podcast
libraries already hold your shows and every episode it has downloaded.
**Connect to a server** asks for its address and then a username and
password, and signs in; after that, **Browse** lists the server's podcast
libraries, their shows and their episodes, in the same episode list as a
feed. **Play** streams the episode from the server, and **Download** goes
through the download queue like any other episode, so it can wait for the
next connection. The two sources stay apart: a server's shows are not
subscriptions, so Refresh all, auto-refresh and auto-delete leave them
alone (delete an Audiobookshelf download from its episode list), and
they play at the default speed rather than one remembered per show.

**Audiobook libraries** are listed beside the podcast ones. A book library
opens on three lists, all from one read of the library: **By title**, **By
author** and **By series** (in series order, "#2" before each title). A
book opens in the same episode list, as its one row: **Play**,
**Download**, the queue, now playing, the speed, the sleep timer and
**Show notes**, which is the book's detail: author, narrator, series,
length, how many files, the description and the chapters with their
times. Audiobookshelf's chapters are the book's, shown on now playing and
used by « Chapter », Chapter » and the end-of-chapter sleep timer. A book
that is many files (a CD rip, an MP3 a chapter) plays as one: one
position, one length, one scrubber across every file, and when a file
ends the next one starts (`multitrack.lua`, which wraps whatever audio
backend there is, so no backend needs to know about playlists). Seeking
or ±30 s across a file boundary opens the file that holds the place.
Downloading fetches the files one at a time through the queue, each with
a fresh sign-in, and picks up at the file it was on if it stops; the
book counts as downloaded once every file is in. Listening progress goes
both ways as for podcasts (`/api/me/progress/<book>`).

The password is sent once, to sign in, and never kept. What is kept is the
token the server returns (an access token that lasts an hour, and a refresh
token that lasts 30 days and is replaced on every refresh), in
`podcast-abs.lua` beside KOReader's settings, written readable by its owner
only; **Sign out** deletes it and ends the session on the server. On a Kobo
that folder is on the FAT partition a computer sees over USB, where file
modes do not exist, as for KOReader's other saved sign-ins. Use the
server's **https://** address; plain **http://** is accepted only for an
address on your own network (a private or tailnet address, or a name such
as `nas` or `nas.local`), with a warning first, and refused for anything
else. The token never appears on a command line, in a log or in a status
file: on device the requests stay in KOReader's process; mpv gets the
header from a private file it reads at start-up, deleted as soon as it has
(never `--http-header-fields` on its command line, which `ps` shows anyone);
the CLI's curl reads its request from a private config file. Streaming
needs a backend that can send a header (mpv today); elsewhere, download.

**Listening progress** is shared with the server both ways, so a show
picked up in the Audiobookshelf app or web player carries on here, and the
other way round. Opening a show reads the server's places for its episodes,
and Play reads the episode's again just before it starts (tap to skip);
where the server's place is newer, it is taken. The place here goes to the
server on a pause, a stop and when the sleep timer stops playback, and
about once a minute while an episode plays; Mark played and Mark unplayed
go too. Offline, the places wait in the library file and go at the next
connection (or by hand: **Send listening progress now**, which says how
many wait). "Newer" is the server's `lastUpdate` against when the place
changed here; the two clocks are only compared when both places moved since
they last agreed, so a reader whose clock is off does not lose a place it
just saved. As everywhere in this plugin, the last minute of an episode
counts as played, where Audiobookshelf counts the last 10 seconds.

```console
$ bin/kopod abs login http://192.168.1.10:13378 --user kevin
warning: plain http: the password and token cross the network unencrypted
password:
signed in to http://192.168.1.10:13378 as kevin
$ bin/kopod abs shows
Podcasts
  1. Planet Money
     NPR  ·  712 episodes
$ bin/kopod abs episodes 1 --limit 1
$ bin/kopod abs download 1 1
$ bin/kopod abs play 1 2 --seconds 20
$ bin/kopod abs progress 1          # places here and on the server
$ bin/kopod abs sync                # send what waits
$ bin/kopod abs books               # a book library: author, series, length, files
  1. Book One
     Ada Tone  ·  Sine Series #1  ·  3:10  ·  2 files  ·  server: 1:20
$ bin/kopod abs book 1              # the detail, with the chapters
$ bin/kopod abs listen 1 --seconds 20   # from the place, across files
$ bin/kopod abs fetch 1             # every file, through the queue
$ bin/kopod abs book-progress 1
```

```console
$ bin/kopod import overcast.opml
imported 23, already subscribed 1, skipped 0, duplicates 2
$ bin/kopod export podcasts.opml
exported 24 subscriptions to podcasts.opml
```

Verified against real feeds, including a **19.3 MB, 2983-episode** one:

| Feed | Size | Episodes | Parse time | Lua heap |
|---|---|---|---|---|
| Planet Money | 2.1 MB | 355 | 0.05 s | +2.7 MB |
| Lex Fridman | 2.0 MB | 503 | 0.11 s | +1.2 MB |
| The Daily | 19.3 MB | 2983 | 0.40 s | +3.0 MB |
| The Daily, `max_episodes = 25` | 19.3 MB | 25 | 0.00 s | +0.7 MB |

## Design

```
podcast.koplugin/
  main.lua           menu wiring, one instance per KOReader screen
  listening.lua      the one player per process: survives opening a book,
                     keeps the place in the background, stops on exit
  ui/
    subscriptions.lua  the show list, add-by-URL, refresh-all
    search.lua         search by show name, and subscribe from the results
    episodes.lua       episode list, download and playback actions
    nowplaying.lua     transport, seek, chapters, position, transcript line
    scrubber.lua       the tap-to-seek bar on now playing
    transcript.lua     the transcript in KOReader's TextViewer
    queue.lua          the download queue, with live progress
    upnext.lua         up next: play now, reorder, remove, clear
  feed/
    xml.lua          pull parser: events, not a tree
    parser.lua       RSS 2.0 + Atom -> channel + episodes with audio
    opml.lua         OPML import and export, on the same pull parser
    transcript.lua   podcast:transcript: SRT, WebVTT, HTML, JSON -> timed cues
    chapters.lua     podcast:chapters JSON, kept beside the audio
    id3.lua          ID3v2 CHAP/CTOC chapter frames from a downloaded MP3
    datetime.lua     RFC 822 / RFC 3339 dates, iTunes durations
  net/fetch.lua      feed GET, and resumable episode download
  net/directory.lua  the iTunes Search API: search URL, bounded JSON reading
  abs/               Audiobookshelf as a second source
    client.lua       its API: sign-in and refresh, libraries, shows, episodes,
                     books (one episode each, its files laid end to end)
    books.lua        a book library by author and by series
    account.lua      server address, tokens (never the password), 0600 file
    http.lua         JSON requests that keep the token off command lines
    source.lua       the sign-in for streams and queued downloads
    progress.lua     listening progress: whose place wins, the queue to send
    sync.lua         when the queue goes: pause, stop, sleep, connect, a minute
  ui/abs.lua         connect, sign in, browse libraries, shows and books
  timeline.lua       one timeline over several files: place <-> file + offset
  multitrack.lua     wraps the backend so a book of several files plays as one
  library.lua        subscriptions + per-episode state, as a Lua literal
  retention.lua      auto-delete: keep the latest N, delete played after D days
  autorefresh.lua    refresh on NetworkConnected; what is new since last time
  queue.lua          download queue: saved, reordered, run one at a time
  upnext.lua         up next: what plays when an episode ends; did it end
  playback.lua       starting an episode: download or stream, speed, place
  scrub.lua          where a tap on the scrubber lands; typed "go to" times
  speed.lua          playback rates, per-show and default; media vs wall time
  sleeptimer.lua     the sleep timer: wall minutes, chapter or episode end
  background.lua     subprocess work that neither blocks nor traps the UI
  koaudio/           ← vendored from shoutkit.koplugin (git subtree)
```

### Five decisions worth knowing about

**Events, not a tree.** A long-running show's feed is megabytes and carries a
thousand `<item>` elements, each of which may hold an entire HTML show-notes
document. On a 256 MB device with no swap, materialising that as nested Lua
tables is how you get an OOM kill. `feed/xml.lua` emits a flat event stream and
`parser.lua` consumes it one event at a time — hence the numbers above.

**Episode state lives apart from the feed.** A refresh replaces the episode
list wholesale. What must survive it is the part the user created: played,
position, downloaded. Keyed by feed URL and guid (a guid is only unique within
its feed), stored separately, and there is a test pinning exactly that.

**Every download resumes.** Episodes are tens to hundreds of megabytes over
Wi-Fi that drops, on a device that powers its radio down aggressively.
Re-downloading 200 MB because the screen blanked at 90 % is not acceptable, so
a partial file is always kept and always continued with a Range request. The
luasocket path also detects a server that *ignores* Range and starts over
rather than appending onto a stale prefix.

**Feeds and downloads run in a subprocess.** `Trapper:dismissableRunInSubprocess`
forks, so parsing a multi-megabyte feed cannot freeze the reader and the user
can cancel. Downloads go through the queue's own runner (`background.lua`),
which forks the same way but shows nothing and captures no taps. Cancelling
SIGKILLs the child — which for a download leaves the partial file that
`net/fetch.lua` resumes from, so cancelling at 90 % costs nothing.

**Advertised metadata is not trusted.** Real feeds get it wrong: one episode in
our test set advertises 17 MB and 18:05 but is actually 19.8 MB and 21:39.
Enclosure length is used for display only; the downloader and the player use
what they actually get.

## Development

Needs `luajit` and `mpv`. No luarocks, no KOReader checkout.

```sh
just test              # 584 unit tests, dependency-free runner
just check             # syntax-check every Lua file
just fuzz              # seeded fuzzing of the parsers (spec/fuzz.lua)
just emulator-smoke    # real KOReader: widget checks, then file manager <-> book switches
just emulator          # launch real KOReader to click around (Tools -> Podcasts)
just cli list
just install-kobo      # copy onto a Kobo mounted as USB mass storage
just vendor-koaudio    # pull koaudio updates from shoutkit.koplugin
```

`just fuzz [iterations] [seed] [target]` mutates real-shaped feeds, OPML files,
transcripts, chapters, ID3 tags, podcast-directory answers and typed times, and checks properties (never raises, only http(s) feed URLs, export then
import gives the same list back, retention never deletes the playing episode,
a download nobody has started in its first week, or anything outside the
download folder, and deletes no more than the cap needs, auto-refresh keeps to its per-show
cap and never lists an episode twice, the scrubber only ever seeks inside the
episode and snaps only onto a nearby chapter start, a directory search gives
only clean http(s) feeds once each, a saved queue reads back well formed
and unchanged, and so does up next, which counts as an episode's end only
playback that stopped on its own within a minute of a known length, an
intact ID3 tag gives back exactly the chapters it was built with, a typed or saved playback speed is always a 0.05 step between
0.8× and 2× whatever the library file holds, and a poll loop at random speeds
never saves a junk position or falls more than 15 s of the episode behind,
a sleep timer counts only time played and fires exactly when it runs out or
at a chapter start or the episode's end, and its fade never goes above where it began,
Audiobookshelf replies give only plain ids, clean titles and episode URLs on the
server's API, and a server address is http only on the local network,
a saved queue of places to send reads back well formed, capped and in order
through any run of saves, pulls and flush results,
no case slower than half a second). Every case
replays from its seed, and a short slice of it runs in `just test`.

`just emulator-smoke` is the one that matters. Unit tests cannot catch a wrong
KOReader API call, because they never load KOReader's frontend; the emulator
harness instantiates the real widgets and fails on exactly that. It downloads a
KOReader release build for you and runs headless via SDL's dummy video driver,
so it needs no display and works over SSH.

It runs KOReader three times: the widget checks, then two runs that play an
episode across the file manager, a book, the reader's menu, a second book and
a suspend, and leave by the Exit event or by closing the file manager. KOReader
builds a plugin instance per screen and closes the old one on every switch, so
those runs check the episode survives each one, keeps its place while you
read, and stops, with its place saved, when KOReader does.

`PODCAST_SMOKE_MPV_URL=http://127.0.0.1:…/episode.mp3` adds four steps that
play that file through the real mpv backend at 1.5× and 2×, and makes the
switch runs play it through mpv, so a real player process has to survive
every switch and be gone after exit (set `MPV_HOME` to a directory whose
`mpv.conf` says `ao=null` to keep it silent). CI leaves it unset. Serve a
local file; the smoke test never needs a real feed.

`PODCAST_SMOKE_ABS_URL=http://127.0.0.1:…` (with `PODCAST_SMOKE_ABS_USER` and
`PODCAST_SMOKE_ABS_PASSWORD_FILE`, a file holding the password) adds steps
against a real Audiobookshelf whose podcast library holds a show of at least
two episodes: the connect dialogs (public http refused, local http warned
about, the password field masked), browsing, a download through the queue
listening progress (a place saved offline waits in the queue and goes
in a background subprocess on connecting; a place moved on the server is
taken when the show opens, and again by Play, which resumes there) and,
with mpv, a stream whose token is checked to be off mpv's command line,
out of its log and out of `ps`. After that run the harness greps the data
directory, KOReader's log and its crash log: the tokens must be in
`podcast-abs.lua` and nowhere else, and the password nowhere at all. A
throwaway server is one container:

```sh
podman run -d --name abs-test --memory 1g -p 127.0.0.1:13378:80 \
    ghcr.io/advplyr/audiobookshelf:2.39.0
```

then create the root user and a podcast library in its web UI (or with
`POST /init`, `/api/libraries` and `/api/podcasts`). CI leaves it unset.

`PODCAST_SMOKE_ABS_BOOKS_URL` (with the same user and password file) adds
steps against a book library holding a book of at least two files in a
series: the three lists, the series in order, the book as one row with its
files and chapters, a download of every file through the queue (each the
size the server says, chapters kept beside them, all deleted by Delete
download) and, with mpv, a stream that starts four seconds before the end
of the first file and has to be playing in the second, at the right place
on the whole book, with the token off mpv's command line. A couple of
`ffmpeg -f lavfi -i sine=…` tones in `Author/Series/Book/` folders make the
book; Audiobookshelf reads the series from the folders.

## Installing on a device

Copy the inner `podcast.koplugin/` directory into KOReader's `plugins/`. On Kobo
that is `.adds/koreader/plugins/` on the KOBOeReader partition, and
`just install-kobo` finds it for you — the device exposes no storage until you
tap **Connect** on its screen.

Then **Tools → Podcasts**. Subscribing, refreshing and downloading all work over
the device's Wi-Fi, so episodes can be waiting on it. Playing reports **"No
audio backend on this device"** until the ALSA/BlueALSA backend exists.

State lives in `$KOPOD_HOME` (default `~/.kopod`), never in KOReader's settings.

### The shared audio core

`podcast.koplugin/koaudio/` is **vendored, not authored here.** It comes from
[`shoutkit.koplugin`](https://github.com/KevinTCoughlin/shoutkit.koplugin) via
`git subtree`, because the device-specific audio plumbing — GStreamer on Kindle,
ALSA plus BlueALSA on Kobo, MediaPlayer on Android — is the last thing that
should exist in two forks.

Edit it *there* and pull it in here:

```sh
just vendor-koaudio
```

The HTTP layer is deliberately **not** shared. Radio needs a small JSON API
client; podcasts need resumable streaming to disk. Different enough that
sharing one module would mean a module that does neither job well.

## Licence

AGPL-3.0, matching KOReader itself.
