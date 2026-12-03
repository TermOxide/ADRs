---
feature: logging
start-date: 2026-09-30
status: draft # draft | accepted | rejected | deferred | superseded by NNN
author: ciznia
related-issues:
  - https://github.com/TermOxide/ADRs/pull/2
  - https://github.com/TermOxide/TermOxide/pull/196 # the original HTML record
  - https://github.com/TermOxide/TermOxide/pull/208
  - https://github.com/TermOxide/TermOxide/pull/213
---

# Logging

## Summary

Where every byte of output goes. The terminal, the IPC channel and both log
destinations are four separate streams, and nothing is written to more than one
of them. The host and the subprocess append to one log file per run, holding a
cross-process lock for each line; the app's records and stray output become its
own `[app]` lines. A release build writes the same records straight to the
file.

Both runtimes use it: the dev runtime ([007](007-dev-runtime.md)) and the
release runtime
([009](009-release-runtime.md)).

ADRs [004](004-serialization.md) to [010](010-cli.md) come from one record of 57
decisions, `D1.1` to `D10.3`, first recorded on 2026-09-30 as the hot-reload
record: HTML pages and a separate spec in the framework repository
(TermOxide/TermOxide#196). They were converted to the format of
[ADR 001](001-adr-process.md) and split by what each part applies to. Each
decision keeps its ID.

## Motivation

The TUI owns the terminal: anything the host, the subprocess or the app prints
there corrupts the screen. The logs still have to reach the app author, from
both processes and from the app, without interleaving mid-line.

## Detailed design

What the implementation must do. When something here looks arbitrary, the
decision behind it in [Alternatives](#alternatives) says why. The § numbers are
the sections of the original spec, shared across ADRs 003 to 010.

### 1. Invariants

7. **The terminal, the IPC channel, and both log destinations are four separate
   streams.** Nothing is ever written to more than one of them.

### 5. Logging

Four destinations. Confusing any two of them is the bug class this section
exists to prevent.

| Destination                  | Content                                      | Mechanism                                                                                |
| ---------------------------- | -------------------------------------------- | ---------------------------------------------------------------------------------------- |
| Outer host's real stdout     | Rendered TUI                                 | Never shared with anything else                                                          |
| Subprocess named pipe        | IPC protocol                                 | Reserved exclusively — §3                                                                |
| Subprocess `stdin`           | Nothing                                      | Null — §3                                                                                |
| Subprocess `stdout`/`stderr` | Stray prints, runtime crash output           | Piped to host, logged line by line (`info`/`debug`) — §3                                 |
| Shared log file              | `[framework:host]`/`[framework:child]` lines | Both processes `OpenOptions::append(true)` directly                                      |
| Shared log file (same file)  | `[app]` lines                                | Guest's `log` records → `log` import; guest's stdout/stderr → line sink (`info`/`debug`) |

- One shared file per host run, tagged per source — not per-source files, not a
  spawned terminal window. Named after the host's start time (no colons) and
  pid, in `termoxide/<app>/logs/` under `dirs::state_dir()`, falling back to
  `dirs::data_local_dir()`: `%LOCALAPPDATA%\termoxide\<app>\logs\` on Windows,
  `$XDG_STATE_HOME/termoxide/<app>/logs/` on Linux (default under
  `~/.local/state/`), `~/Library/Application Support/termoxide/<app>/logs/` on
  macOS; `<app>` is the executable's file stem. `TERMOXIDE_STATE_DIR` replaces
  that directory on every platform, giving `<dir>/<app>/logs/`. The host passes
  the path to the child at spawn. A run deletes the oldest files of the
  directory beyond 20.
- Framework code logs through the `log` facade (`log::info!` etc.); the backend
  formats each tagged line and commits it under the lock below. It writes the
  framework's records from `debug` and other crates' only from `warn`:
  `wasmtime`'s compiler alone logs about a hundred thousand `debug` lines per
  component.
- Every writer formats the full line first, then writes it **while holding an
  exclusive cross-process lock on the log file for the entire write** — held for
  that one line only, never across user code. A single `write_all` call is
  **not** sufficient on its own: `Write::write_all` loops on `write` after a
  short write, so one call can become several syscalls, and
  `O_APPEND`/`FILE_APPEND_DATA` only makes each *syscall* atomic, not the
  logical line. Routing every record through one writer that owns the file is an
  equivalent alternative, but here it would mean carrying log records over the
  IPC channel reserved in §3. Stress-tested: two uncoordinated processes writing
  20,000 lines each, one `write_all` per line, concurrently, to the same file —
  40,000 lines, zero malformed, on this project's Windows/NTFS setup. That is
  evidence the common path behaves, not proof of the guarantee; a short write is
  exactly the case such a run is unlikely to hit. The OS releases the lock if
  the holding process exits or is killed.
- With `File::lock`, each process also serialises its own threads' writes (a
  mutex): on Unix the lock belongs to the open file, shared by all its threads.
  Both processes open the file readable as well as appending: Windows refuses to
  lock a handle opened with `append(true)` alone.
- Both processes log their panics through the logger. The host's hook then hands
  over to the hook installed before it (an app's own, such as `color_eyre`'s);
  the child's doesn't, since its stderr is relayed into the log already.
- App-side output never uses `WasiCtxBuilder::inherit_stdio()` — that wires the
  guest directly to the subprocess's own stdio, so its output would reach the
  log only as the child's relayed `stdout` (§3), tagged as the framework's
  rather than the app's. The guest's stdout and stderr go to a line sink
  instead: one buffer shared by every stream `wasmtime` opens, committing each
  completed line under the same lock as every other writer, whatever the app's
  write pattern; stdout at `info`, stderr at `debug`.
- The guest installs a `log::Log` backend before building the app, forwarding
  each record through the `log` import, so the app author uses ordinary
  `log::info!`/`warn!`. It forwards every crate's records from `debug` up:
  inside the guest it can't tell the app's crates from its dependencies. Records
  and output are both tagged `[app]`.

## Examples and Interactions

An app that calls `println!` while it runs doesn't print over the TUI: its
stdout goes to the line sink, and the line shows up in the run's log file
tagged `[app]` (§5).

## Drawbacks

- Every line written to the log takes a cross-process lock on the file (§5).

## Alternatives

Each decision below states what was decided, the alternatives considered, the
reasoning, and the consequences. Its status is one of: **accepted**, decided and
in scope for v1; **deferred**, out of v1, structurally preserved; **reserved**,
shape fixed, capability unbuilt; **unverified**, rests on an unchecked claim.
Superseding a decision means adding a new one rather than editing the old; the
rejected alternatives are the record's main value.

### Domain 6: Log separation

Four destinations, not two — and why a passing concurrency stress test is
evidence, not a guarantee.

#### D6.1

**Four separate destinations: terminal, IPC channel, framework log, app log —
never sharing a stream** (accepted)

The rendered TUI lives exclusively on the outer host's real stdin/stdout. The
IPC channel is a dedicated named pipe ([D4.2](008-fault-isolation.md#d42)) and
carries nothing else; the subprocess's own stdin/stdout/stderr are not part of
it: stdin is null, and stdout/stderr are relayed into the log by the host
([D4.4](008-fault-isolation.md#d44)). Framework diagnostics and app-emitted log
lines both go somewhere that is neither the terminal nor the pipe.

##### Reasoning

"Separate stdout and stderr" sounds like enough streams until you notice they
can still both end up attached to the same terminal the TUI is rendering into.
Two streams isn't the same as two *destinations*; the real requirement is
destinations, and there turn out to be four of them once the subprocess exists.
Putting the protocol on its own pipe rather than on the child's stdio is what
keeps the IPC destination from being something a stray print can reach.

#### D6.2

**Framework and app logs share one tagged file, not per-source files or a
spawned terminal** (accepted)

Both write `[framework:host]`/`[framework:child]`/`[app]`-tagged lines to the
same file, opened directly by each process's logger. The file is never handed to
a child as its stdio; the child's printed output reaches it relayed by the host
([D4.4](008-fault-isolation.md#d44)).

##### Alternatives considered

- **Separate log files per source.** Loses the one thing a single file gives for
  free: chronological interleaving between "host says it's rebuilding" and "app
  says its state just reset" — two files force manually cross-referencing
  timestamps.
- **Spawn a second terminal window** for live log viewing. Heavier,
  platform-specific (a different spawn mechanism per OS/terminal emulator), and
  breaks over SSH or in any headless environment — not standard practice for a
  TUI tool.

##### Reasoning

This is also, independently, a live bug fix: the framework's own current
`eprintln!("[termoxide_hot_reload] ...")` diagnostics write to real stderr
today, and only looked clean throughout this project's own testing because every
test redirected via `2>&1 | tee <file>`. Run any current draft in an
unredirected terminal and those lines corrupt the alternate-screen display.

#### D6.3

**A log line is committed under cross-process exclusion, not on the assumption
that one `write_all` is one write** (accepted)

Any process appending to the shared log file formats a complete line first, then
writes it while holding an exclusive cross-process lock on the log file for the
*entire* write. The lock is held only for that one line's write, never across
user code. A single `write_all` call, on its own, is not sufficient.

##### Alternatives considered

- **One `write_all` per line, no lock** — what this decision originally said.
  Rejected: it relies on a single call being a single syscall, which the
  standard library does not promise (see Reasoning).
- **Route every record through a single writer** that owns the file, so there is
  only ever one appender. Valid, and it would remove the need for a lock — but
  here the only way for the subprocess to reach the host's writer is the IPC
  channel, which [D4.2](008-fault-isolation.md#d42) reserves exclusively for the
  protocol. Carrying log records over it would blur the four-destination
  separation in [D6.1](#d61) and make logging depend on the host being
  responsive.

##### Reasoning

`O_APPEND`/`FILE_APPEND_DATA` makes "seek to end + write" atomic *per syscall*,
so two processes writing concurrently never clobber each other's file offset.
That is all it guarantees. It does not make a logical line atomic, and
`Write::write_all` is specified to call `write` in a loop until the whole buffer
is written — so after a short write, one `write_all` call becomes several
syscalls, and another process can append between them and split the line. Short
writes to a local regular file are rare, but they are permitted behaviour, not a
bug, and larger lines and non-local filesystems make them more likely.

A concurrency stress test was run: two real, uncoordinated OS processes each
wrote 20,000 lines to the same file concurrently, one `write_all` per line.
Result: 40,000 lines, zero malformed, all present and distinct, on this
project's actual Windows/NTFS setup. Treat that as evidence the common path
behaves, not as proof of the guarantee — a short write is exactly the case a run
like that is unlikely to hit, so a clean result cannot exclude it.

##### Consequences

A process killed while holding the lock does not wedge logging: the operating
system releases file locks when the holding process exits, so the hang-recovery
in [D5.7](007-dev-runtime.md#d57) and the subprocess kill in
[D4.1](008-fault-isolation.md#d41) stay safe with respect to the log. Lines are
still tagged per source ([D6.2](#d62)); the lock only orders the writes, it does
not merge them.

This is a property of the *writing discipline*, not of shared append-mode files
in general — which is why [D6.4](#d64) routes the app's output through a
framework-owned sink that takes the same lock, rather than trusting the app's
own write pattern.

Implemented with `File::lock`, which needed two additions. On Unix that lock
belongs to the open file and is shared by every thread using it, so it does not
keep one process's threads apart: each process also serialises its own writes
with a mutex. On Windows `LockFileEx` refuses a handle with neither read nor
write access, which is what `append(true)` alone opens, so both processes open
the file readable as well as appending.

#### D6.4

**App-side logging goes through a framework-owned sink, never
`.inherit_stdio()`** (accepted)

The app's stdout and stderr point at a sink the framework controls, never at an
inherited file descriptor: one buffer shared by every stream `wasmtime` opens,
which commits each completed line under the same exclusive lock as every other
writer ([D6.3](#d63)), however many `print!`/`write!` calls the app makes —
stdout at `info`, stderr at `debug`. The guest also installs a `log::Log`
backend before building the app, which forwards each record through the
component's `log` import ([D3.9](007-dev-runtime.md#d39)). Both are tagged
`[app]`.

##### Alternatives considered

- **`WasiCtxBuilder::inherit_stdio()`** — wires the guest's fds directly to
  whatever the subprocess's own stdio currently is. That used to be the IPC
  channel, which made this actively destructive; with the protocol on its own
  named pipe ([D4.2](008-fault-isolation.md#d42)) it can no longer corrupt the
  protocol, but it is still rejected. The subprocess's stdio is null
  ([D4.4](008-fault-isolation.md#d44)), so inheriting it would silently discard
  every line of app output, and it bypasses the framework sink and the lock
  [D6.3](#d63) requires — the app's output would never reach the log file under
  the one writer discipline.

##### Reasoning

Raw `println!`/`eprintln!` were confirmed live to compile but silently no-op at
runtime on `wasm32-unknown-unknown` with no WASI wired — no output, no panic, no
error. Once WASI stdio is wired (D7.1), the correctness burden for D6.3 has to
live in the sink implementation, not in a convention the app author is expected
to follow — the whole point of D1.3 is not restricting what the app author
writes, so the framework absorbs the discipline instead.

Ordinary Rust logging (the `log` crate's `info!`/`warn!` macros) is preferred
over raw `print!` for app code generally: the framework can install a `log::Log`
backend once, inside the same macro that generates the rest of the app's
exports, and the app author never has to know the transport underneath is a
custom sink rather than a real stdout.

#### D6.5

**One log file per host run, timestamped, in the platform's per-user location**
(accepted)

The host creates the file at start, named after its start time without colons
(invalid on Windows) and after its pid, so two runs started in the same second
get separate files, and hands its path to the child at spawn, like the pipe
name. It lives in `termoxide/<app>/logs/` under the per-user state directory
where the platform has one, and under the local data directory otherwise
(`dirs::state_dir()`, falling back to `dirs::data_local_dir()`):
`%LOCALAPPDATA%\termoxide\<app>\logs\` on Windows,
`$XDG_STATE_HOME/termoxide/<app>/logs/` on Linux (by default under
`~/.local/state/`), and `~/Library/Application Support/termoxide/<app>/logs/` on
macOS. The `TERMOXIDE_STATE_DIR` variable replaces that directory on every
platform, giving `<dir>/<app>/logs/`: `dirs` reads a variable on Linux only, so
nothing else lets a test, or a user, move the files on Windows or macOS. `<app>`
is the executable's file stem: the framework cannot see the app's crate name at
run time. A run deletes the oldest files of the directory beyond 20, so someone
running a shipped app doesn't collect one per run forever.

##### Alternatives considered

- **Windows' roaming `%APPDATA%`** — meant for settings that follow a user
  between machines, and synced on domain profiles. Logs are per-machine and can
  grow large.
- **`~/.local/termoxide/` on Unix** — not one of the XDG base directories, which
  put logs and history under "state".
- **`~/Library/Logs/` on macOS** — the platform's own log location, but `dirs`
  has no function for it, so it would need a branch of its own; the fallback
  keeps one code path for every platform.

##### Consequences

Files accumulate, one per run; how many to keep is not decided.

#### D6.6

**Framework code logs through the `log` facade** (accepted)

Both sides of the framework use ordinary `log::info!`/`warn!`/…; a
framework-owned backend formats the tagged line and commits it under
[D6.3](#d63)'s lock. The child output relayed by the host
([D4.4](008-fault-isolation.md#d44)) and the app sink ([D6.4](#d64)) end in the
same writer. Both processes log their panics through it; the host then hands
over to the panic hook installed before its own (an app's, such as
`color_eyre`'s), so a host panic still prints, while the child doesn't, its
stderr being relayed already. The framework's own records are written from
`debug`, other crates' only from `warn`: `wasmtime`'s compiler alone logs around
a hundred thousand `debug` lines per component. Inside the guest, every crate's
records are forwarded from `debug`: it can't tell the app's crates from its
dependencies.

##### Reasoning

The facade is what Rust code already writes; a framework-specific logging API
would be one more thing to learn, and the guest-side sink of D6.4 already plans
to install the same kind of backend for the app.

## Prior art

None.

## Unresolved questions

Unverified, to check before relying on:

1. Windows' exact atomic-append guarantee for `OpenOptions::append(true)` under
   all handle-sharing modes — stress-tested for this project's own read/write
   pattern (§5), which is evidence, not proof; Windows' documented guarantee is
   narrower (a handle opened with only `FILE_APPEND_DATA`) than what Rust's
   cross-platform `.append(true)` is confirmed to request in every case. The §5
   lock makes the line-level guarantee independent of this. The lock itself is
   now tested on Windows and Linux: three processes append concurrently in the
   logging tests, and with each line deliberately written in two halves the lock
   kept every line whole, while without it lines interleaved. This also surfaced
   the read-access requirement in §5.

## Future work

None.
