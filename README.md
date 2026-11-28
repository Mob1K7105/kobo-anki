# kobo-anki

Anki flashcards on a Kobo (KOReader), with two-way AnkiWeb sync, so reviews
done on the Kobo show up in AnkiDroid and vice versa.

## How it works

- `ankikobo/`: a small Rust program built on **Anki's own engine** (rslib,
  vendored at `vendor/anki`, tag 26.09.4). It does AnkiWeb login/sync (normal,
  full, media), the v3 scheduler (FSRS/SM-2 exactly as Anki), and card
  rendering. It runs as a helper on the Unix socket `/tmp/ankikobo.sock`
  while you review (one JSON line per request/reply), and quits after 10
  idle minutes, when the device sleeps, or when KOReader closes.
  Not TCP: on a Kobo, 127.0.0.1 doesn't exist unless Wi-Fi is on (that
  froze the first on-device try). The plugin talks to the socket through
  LuaJIT's FFI with a deadline on every step, so a missing or stuck helper
  gives an error message within 8 s (30 s if it is up but still opening a
  big collection), never a hang. The helper closes the files it inherits
  from KOReader (touchscreen, buttons) so it can't block the Kobo's input
  after KOReader exits, and `/tmp/ankikobo.lock` keeps it to one copy.
- `plugin/ankikobo.koplugin/`: the KOReader plugin. Main menu → Tools → Anki:
  review, sync, AnkiWeb login, card text size, refresh setting. The ☰ button
  in the deck list and while reviewing has brightness and warmth (KOReader's
  own light dialog), undo and text size.
- `nickelmenu/anki`: a NickelMenu entry, **Anki**, that creates the one-time
  marker `/tmp/ankikobo-autostart` and starts KOReader straight
  into the deck list; closing the deck list returns to the Kobo home screen
  (its ☰ button offers "Open KOReader" instead).

On the Kobo the data lives in `.adds/koreader/anki/` (collection, media,
`auth.json` holding the AnkiWeb sync key; the password is never stored).

## Build and install

```sh
build/fetch-vendor.sh [--tests]     # Anki's source (+ KOReader for Linux, for the tests)
build/build-kobo.sh                 # Docker cross-build -> dist/ankikobo (ARMv7, NEON)
./install.sh /run/media/$USER/KOBOeReader
(cd ankikobo && cargo build --release --examples)   # desktop build + test tools
```

## Testing without the Kobo or AnkiWeb

- `ankikobo/examples/syncserver.rs`: Anki's own sync server, local only:
  `SYNC_USER1=test:secret SYNC_BASE=/tmp/x SYNC_PORT=27701 SYNC_HOST=127.0.0.1 target/release/examples/syncserver`
- `ankikobo/examples/seed.rs DIR [N]`: test collection (N>4: 8 decks, N notes).
- One-shot CLI: `ankikobo --dir DIR login --server http://127.0.0.1:27701/`
  (user/pass on stdin), `sync [--full-download|--full-upload]`, `decks`,
  `next --deck ID`, `answer --deck ID --card CID --rating 1-4 --ms N`.
- `tests/flow.lua`, `tests/screens.lua`, `tests/restart.lua` (shortcut start,
  restart, stale marker), `tests/sync.lua` (login + first sync through the
  plugin, against the local sync server): run with KOReader's luajit (see the
  env vars below); `tests/bench.py BINARY COLLECTION_DIR` benchmarks the helper.
- `vendor/koreader-linux` (KOReader v2025.10 Linux build) runs the plugin's
  real widgets headless: `SDL_VIDEODRIVER=dummy EMULATE_READER_W=1264
  EMULATE_READER_H=1680 KO_HOME=... ./luajit script.lua`, then
  `Screen.bb:writePNG()`.

## Performance choices

Measured on desktop with a 20,000-card, 8-deck collection (`tests/bench.py`,
`tests/flow.lua`); the Kobo is roughly 10-20x slower, so ms here ≈ tens of ms there.

Helper:
- Stays running during a session: no per-card process start, and undo works.
- SQLite built with `DEFAULT_WAL_SYNCHRONOUS=1` (NORMAL) and `MEMSTATUS=0`
  (`ankikobo/.cargo/config.toml`): no fsync per answer (1.1 → 0.2 ms median).
  The DB stays consistent; at worst the last answers before a sudden power
  cut are lost. The plugin closes the collection (checkpoint) on sleep.
- HTTP/TLS client created only for login/sync (start-up 7 → 3 ms).
- `serve --warm` (used when the NickelMenu shortcut starts the helper while
  KOReader loads, or when the first request is the deck list): deck list
  ready in advance (19 → 0.2 ms) and the last-studied deck's queue built.
- Remembers the current deck (no lookup per answer).
- Each card reply carries `upcoming`: the next queued card's question
  (right 60/60 on reviews; the plugin checks the id, so a miss is harmless).
- Single-threaded tokio runtime; opt-level 3, fat LTO, 1 codegen unit;
  ARM build tuned like KOReader's (`-mtune=cortex-a9 -mfpu=neon`).

Plugin:
- While the question shows, the answer is laid out and drawn off-screen;
  while the answer shows, the upcoming question is. Tap → painted screen
  went from ~4 to ~2 ms (desktop), both for "Show answer" and the next card.
- Showing the answer refreshes only the area below the title bar; card
  changes use "ui" refresh, with a flash every N cards (setting).
- Helper started with one shell fork (no chmod; FAT files are executable,
  chmod is only a fallback on "permission denied").
- The shortcut starts the helper before KOReader, so the collection opens
  and the deck list is prepared during KOReader's start-up (2-3 s on a
  Libra 2). The plugin then only starts a helper if none is running.
- Shortcut starts KOReader in the empty folder `anki/launch`, so it doesn't
  open the last book or build the cover grid behind the deck list. The
  plugin restores KOReader's `lastdir` (kept in `ankikobo_lastdir`), and the
  deck list's ☰ → "Open KOReader" jumps to the home folder.

Considered, not done: downscaling images (MuPDF already decodes big JPEGs at
reduced size; only huge PNGs would gain); persistent socket (≈0.2 ms/request).

## Troubleshooting

On the Kobo: `.adds/koreader/anki/helper.log` (every failed request, with
Anki's technical detail; the previous run is in `helper.log.old`) and
`.adds/koreader/crash.log` (lines with `ankikobo:`).

## Not supported

Audio, type-in answers, card JavaScript. Huge images decode slowly on the Kobo.

## License

AGPL-3.0-or-later (see `LICENSE`), like Anki and KOReader, which this builds on.
