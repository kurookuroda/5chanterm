# x5ch-cr

Crystal port of [x5ch-go](https://github.com/Neko-Kuroi/termchan) (a Go port of
the Ruby CLI [x5ch](https://github.com/kogfx/x5ch)) — a terminal 5ch browser
with a Discord mirroring/transfer feature.

**Lineage:** Ruby (`kogfx/x5ch`, untyped) → Go (`Neko-Kuroi/termchan`, types
fixed here) → Crystal (this repo, ported from the Go source with the Ruby
original as a cross-reference).

## Status

All functionality from x5ch-go is ported and verified, including
`export-batch`. This includes
the full interactive TUI (menus, boards, threads, pager, search, Discord
transfer queue, history management) and the non-interactive subcommands
(`search`, `read`, `export`, `export-batch`, `webhook-send`).

The `search` subcommand supports the same `--backend auto|find|ff5ch`
(default `auto`: find.5ch.io first, falling back to ff5ch) and
`--sort asis|new|count` options as the Go/Python versions, and
`webhook-send` posts `export`/`export-batch` JSON to Discord webhook
URLs (no bot token needed), configured via `--webhook-url` or
`~/.x5ch_webhooks.json`.

The `search` and `read` subcommands also accept `--translate LANG`
(with `--interval SEC`, default 1.0, and `--no-cache`): thread titles
and post messages are translated from Japanese into the given language
via Google Translate's gtx endpoint, and returned in additional
`title_translated` / `message_translated` fields plus a `translation`
summary in the envelope. Translations are queued one at a time,
retried up to 5 times with doubling waits, and cached in
`~/.cache/x5ch/translate_<lang>.jsonl`; URLs, `>>N` anchors and
ASCII-art lines are kept verbatim. Failures are handled by cause:
an HTTP 429 aborts translation for the remaining items (completed
ones are kept), content-caused failures skip only that item, and
transient network errors are retried up to 5 times with doubling
waits. `--jobs 2` translates two items concurrently (the default is
serial, one at a time; values above 2 are clamped to 2). Without
`--translate`, output is unchanged. This mirrors the translation feature of the hn_rs/hn_py
Hacker News readers.

Beyond the Go source, this port adds an **in-TUI thread export** feature (see
below) that writes a Markdown/JSON snapshot of a thread to disk from directly
within the interactive browser, without going through the `export`
subcommand.

## Layout

```
src/x5ch/
├── fivechbrowser/   # HTTP fetch, HTML/JSON parsing, board menu, thread list,
│                     # find/ff5ch search, next-thread detection, browser facade,
│                     # archival export, shared interfaces
├── history/         # JSON-file-backed read-history store
├── discord/         # Discord bot client (thread creation, message posting)
├── webhook/         # Discord webhook sender (webhook-send subcommand)
├── translate/       # Japanese→LANG translation for search/read (gtx client,
│                     # persistent cache, chunking, URL/anchor/AA protection)
├── transfer/        # background queue worker that mirrors threads to Discord
├── terminal/         # raw-mode toggling, terminal size, East-Asian width
│                     # calculation — shared by pager/ and selector/
├── pager/           # scrollable thread-content viewer
├── selector/        # generic paginated list picker (menus, boards, threads)
└── cmd/             # config, PID/lock handling, subcommands, screen
                      # rendering helpers, and main.cr (entry point)
```

12 directories, 30 files. `terminal/` has no equivalent in x5ch-go; it was
split out during the Crystal port because both `pager/` and `selector/` need
the same raw-mode/size/width logic.

## Building

Requires Crystal 1.11.2+.

```sh
crystal build src/x5ch/cmd/main.cr -o x5ch
./x5ch                                    # interactive TUI
./x5ch search <keyword> [--backend auto|find|ff5ch] [--sort asis|new|count] [--translate LANG] [--interval SEC] [--jobs N] [--no-cache]  # one-shot JSON search
./x5ch read <board_url> <dat_file> [--translate LANG] [--interval SEC] [--jobs N] [--no-cache]  # one-shot JSON thread read
./x5ch export <board_url> <dat_file> [--since-num N]   # archival JSON export
./x5ch export-batch --source history|queue [--incremental]  # batch archival export
./x5ch webhook-send <json_file|-> [--webhook-url URL ...]   # post export JSON to Discord webhooks
```

Configuration is via environment variables (all optional, sensible defaults
under `$HOME`):

| Variable | Purpose |
|---|---|
| `X5CH_DISCORD_BOT_TOKEN` | Discord bot token (transfer feature disabled without it) |
| `X5CH_DISCORD_CHANNEL_ID` | Discord channel to create threads in |
| `X5CH_HISTORY_FILE` | default `~/.x5ch_history.json` |
| `X5CH_QUEUE_FILE` | default `~/.x5ch_queue.json` |
| `X5CH_WEBHOOK_URLS_FILE` | default `~/.x5ch_webhooks.json` |
| `X5CH_LOCK_FILE` | default `~/.x5ch.lock` |
| `X5CH_PID_FILE` | default `~/.x5ch.pid` |
| `X5CH_EXPORT_DIR` | default `./x5ch_exports` (relative to the directory `x5ch` is run from — deliberately *not* `$HOME`, see below) |

## Thread export (Markdown/JSON)

From inside the interactive TUI, any thread can be exported to a file without
using the `export` subcommand:

- **While reading a thread** (in the pager): press `e` to save it as
  Markdown, or `E` to save it as JSON.
- **From a thread list or search-result list** (before opening a thread):
  press `e`/`E`, then enter the row number of the thread you want — same
  interaction pattern as the existing `m` (Discord queue) and `H` (history
  delete) per-row actions.

Both entry points re-fetch the thread via
`FivechBrowser::Browser#export_thread_data` (the same archival fetch the
`export` subcommand uses — richer than the display data already on screen)
and write one file to `X5CH_EXPORT_DIR`, named
`{dat_file}_{sanitized thread title}.{md,json}`. The JSON file is exactly the
`export` subcommand's `ExportResult` structure (`source`/`thread`/`posts`);
the Markdown file (`ExportResult#to_markdown` in `fivechbrowser/export.cr`) is
a human-readable rendering of the same data — a metadata header followed by
one section per post.

`X5CH_EXPORT_DIR` defaults to `x5ch_exports/` under the **current working
directory** (where `x5ch` was launched from), not `$HOME` like the other
paths in the table above. This was a deliberate deviation: in sandboxed dev
environments (Codespaces, Colab, etc.) the home directory can live on a
different mount than the one the user is actually browsing, making
home-relative output silently invisible even though the file was written
successfully.

## Testing approach

Every module was verified by writing a throwaway test file, compiling it with
`crystal build -o bin` (never `crystal run` — see below), and running the
resulting binary — never by type-checking alone.

This mattered because `crystal build --no-codegen` (used for quick syntax/type
checks throughout development) **does not type-check a method body unless
something in the program actually calls it.** A method full of typos or
missing requires can pass `--no-codegen` cleanly if nothing exercises it. This
was confirmed directly: a method calling a nonexistent function compiled with
exit 0 as long as nothing called that method. Three real bugs (a wrong
`URI` method name, two missing `include`s) only surfaced once `main.cr` wired
every module together and were invisible to all the individual per-file
checks that preceded it.

Interactive modules (`pager`, `selector`, `cmd/menus.cr`, `cmd/content.cr`,
`cmd/main.cr`) were tested against a **real pseudo-terminal** (`openpty` via
FFI), not mocked input/output, since raw-mode behavior, terminal escape
sequences, and concurrent read/write timing don't show up any other way. Key
practices that came out of that:

- One persistent reader fiber per PTY side, pushing into a buffered
  `Channel(Bytes)`, drained with `select` + `timeout` — not a new fiber per
  read attempt (abandoned fibers silently steal bytes meant for later reads).
- `crystal build -o bin && ./bin`, not `crystal run` — the latter intermittently
  hung on PTY-driven programs in this environment for no clear reason.
- Draining "until N seconds of silence" doesn't work against a process that
  emits output on a steady cadence shorter than N (looks exactly like a hang);
  drain for a fixed total duration instead.
- Sending a raw `0x03` byte to a *separate child process* over a PTY does not
  reliably become a real `SIGINT` unless that process has been made a session
  leader with a controlling terminal (`setsid` + `TIOCSCTTY`), which plain
  process spawning doesn't set up. `Process.signal(Signal::TERM, pid)` is a
  more reliable way to test signal-triggered cleanup paths.

Most tests were re-run 3× to rule out fiber-scheduling flakiness.

## Notable deviations from and fixes to the Go source

- **`fivechbrowser/parse.cr`**: the Ruby original's "restore stripped `h`"
  regex (`/(^|[^h])(tps?:\/\/)/`) is buggy and corrupts already-correct URLs
  (`http://` → `hthtp://`), confirmed by direct testing. The Go port fixed
  this with a negative lookbehind; Crystal's native `Regex` lookbehind support
  let this port follow Go's fix directly.
- **`fivechbrowser/parse.cr`**: `parse_posts` (used by the interactive pager)
  only manually replaced `&gt;`/`&lt;`/`&amp;`, inherited as-is from the Ruby
  original — the exact same incomplete-entity-decoding bug that
  `fivechbrowser/export.cr`'s `extract_plain_text` had already fixed with
  `HTML.unescape` for the archival export path. Confirmed by a user seeing
  raw `&quot;`/`&#39;` in the TUI that the exported Markdown/JSON correctly
  decoded. Fixed by switching `parse_posts` to `HTML.unescape` as well, so
  both paths now decode entities identically.
- **`fivechbrowser/export.cr`**: Crystal's `Time#to_rfc3339` always forces
  UTC, unlike Go's `time.RFC3339Nano` which preserves the original offset.
  A custom formatter (`format_rfc3339_nano`) reproduces Go's exact output,
  including trailing-zero fraction trimming.
- **`fivechbrowser/nextthread.cr`, `fivechbrowser/browser.cr`**: both had a
  URL-building bug using `URI#host` (drops the port) instead of `URI#authority`
  (`host[:port]`) — found via a test against a non-default-port mock server.
- **`pager/pager.cr`**: the first draft invented a `/`-search feature and a
  background-fiber key reader, neither of which exist in the real
  `pager.go`. It was rewritten from scratch to match the actual Go source
  (single synchronous blocking read loop, `ContentItem`-styled-line renderer,
  `contextAt`-based `Result{thread, res}`) after this was caught by a test
  failure and a careful re-read.
- **`selector/selector.cr`, `terminal/terminal.cr`, `cmd/content.cr`,
  `cmd/main.cr`**: a separate, real, confirmed bug — inherited directly from
  `x5ch-go/selector/selector.go`'s `startKeyReader`, not introduced by this
  port — where every call to `Selector.run` spawned a brand-new background
  reader goroutine/fiber with **no way to stop it**. When the call returned,
  that reader stayed alive, blocked on the next byte, and competed with
  whatever read the terminal input next (a following `Selector.run`,
  `Pager#start`, or `content.cr`'s `wait_for_key`) — silently "eating" the
  next keypress. Reproduced deterministically (5/5 runs) via PTY: a
  selection's Enter key would vanish, requiring a second Enter to proceed.
  Fixed by replacing the "spawn a fiber per call" design with a single
  `Terminal::KeyReader` created once at program start and threaded through
  every screen (`Selector.run`, `Pager#start`, `wait_for_key`) for the rest of
  the process's lifetime — since a graceful "please stop" signal can't
  interrupt a fiber already blocked in a real blocking read, avoiding a second
  reader entirely is the only complete fix. Verified fixed (5/5 clean runs)
  with the same repro harness, and all previously-passing tests re-verified
  against the new signatures.
- **`terminal/terminal.cr`**: `IO::FileDescriptor#raw!`/`#cooked!` do not
  durably change terminal mode in Crystal 1.11.2 — an internal `ensure`
  always reverts them immediately. Replaced with hand-rolled
  `enable_raw_mode`/`restore_mode` using `tcgetattr`/`cfmakeraw`/`tcsetattr`
  directly, verified against a real PTY.
- **`transfer/worker.cr`**: Crystal has no `sync.Cond` equivalent. Implemented
  the wait/signal/broadcast pattern by replacing a `Channel(Nil)` with a fresh
  one and closing the old one — any fiber blocked on `receive` for the old
  channel wakes immediately with `Channel::ClosedError`, which is treated as
  the wake signal.
- **`selector/selector.cr`**: ported `ReadLine`'s byte-by-byte input handling
  as-is, including an inherited limitation from the Go source — it mishandles
  multi-byte UTF-8 (e.g. Japanese) typed live into search/number prompts,
  since each byte is converted independently rather than reassembled into
  proper codepoints.

## Recurring Crystal gotchas found during this port

1. `crystal build --no-codegen` doesn't check unreached method bodies (see
   Testing approach above).
2. An unqualified call to a `def self.foo` from inside a `class` nested in a
   `module`, or from an instance method of the same class, does not resolve —
   it must be qualified. Two `def self.` methods in the *same* module/class
   scope can call each other unqualified, though.
3. A method with an explicit `: Nil` return type silently discards whatever
   its body evaluates to.
4. Crystal `Channel`s raise `Channel::ClosedError` on `receive` from an
   already-closed channel; Go's channels return the zero value instead.
5. `require` only accepts relative paths or shard names, never absolute
   filesystem paths.
6. A `Regex` literal's `/m` modifier enables DOTALL (`.` matches newlines,
   Ruby/Onigmo convention) **and, distinctly from Ruby, also switches `^`/`$`
   from matching only string-start/end to matching at every line boundary.**
   In Ruby, `^`/`$` are *always* line anchors regardless of any flag, so this
   second effect is invisible there. In Crystal, `^`/`$` are **not** line
   anchors by default — only `/m` turns that on, at the same time as DOTALL.
   Confirmed directly: `/^line2$/ =~ "line1\nline2\nline3"` is `nil`, while
   `/^line2$/m =~` the same string returns a match. So Crystal's `/m` isn't
   simply "DOTALL instead of multiline" — it's DOTALL *and* multiline
   together, a combination that doesn't match either Ruby's or PCRE's typical
   `/m`/`/s` split.
7. `next` cannot be used inside a `Proc` literal.
8. Reusing a variable name across unrelated top-level `spawn`/`select` blocks
   in one script file unifies its inferred type across the whole file, which
   can produce spurious type errors far from the real problem.
9. A background fiber blocked in a real blocking read cannot be stopped by a
   polite "please exit" signal alone — it won't notice until its current read
   call returns, by which point it may have already consumed data meant for
   someone else. If a reader like this must be reused across calls, create it
   once and share it; don't spawn a fresh one per call intending to discard
   the old one afterward.