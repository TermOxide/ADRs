---
feature: fault-isolation
start-date: 2026-09-30
status: draft # draft | accepted | rejected | deferred | superseded by NNN
author: ciznia
related-issues:
  - https://github.com/TermOxide/ADRs/pull/2
  - https://github.com/TermOxide/TermOxide/pull/196 # the original HTML record
  - https://github.com/TermOxide/TermOxide/pull/197
  - https://github.com/TermOxide/TermOxide/pull/211
  - https://github.com/TermOxide/TermOxide/pull/216
---

# Fault isolation

## Summary

How the dev runtime survives an app that hangs, crashes or breaks the protocol.
`wasmtime` runs in a subprocess the host owns, reached over a named pipe
reserved for the protocol, while the terminal stays in the host. An epoch
deadline bounds every guest call and a flat timeout the round trip; a trap
discards the generation and the previous one keeps running. A subprocess that
dies is respawned, up to 3 times in 10 s, its last frame shown with a notice
meanwhile.

It keeps [007](007-dev-runtime.md) running.

ADRs [004](004-serialization.md) to [010](010-cli.md) come from one record of 57
decisions, `D1.1` to `D10.3`, first recorded on 2026-09-30 as the hot-reload
record: HTML pages and a separate spec in the framework repository
(TermOxide/TermOxide#196). They were converted to the format of
[ADR 001](001-adr-process.md) and split by what each part applies to. Each
decision keeps its ID.

## Motivation

A hot-swapped module is code that was just edited: it will sometimes loop or
crash, and that must never take the host down or propagate to process exit.

| Question                                                     | Answer                                                                                                                                                                                                                 |
| ------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| How do you catch a hot-swapped module that hangs or crashes? | **Two independent layers.** Epoch interruption bounds a call with no guest cooperation; a flat subprocess-level timeout catches everything that isn't a wasm call at all. [Domain 5](#domain-5-hang--crash-protection) |

## Detailed design

What the implementation must do. When something here looks arbitrary, the
decision behind it in [Alternatives](#alternatives) says why. The § numbers are
the sections of the original spec, shared across ADRs 003 to 010.

### 1. Invariants

5. **A trap or a failed rebuild discards the current generation and keeps the
   previous one running.** Never propagate to process exit.

### 3. Process & IPC

```text
outer host (owns the terminal, invariant 2)
  │  spawns, framework-authored
  ▼
subprocess (hosts wasmtime; no TTY, renders nothing)
  │  dedicated named pipe, reserved exclusively for this
  ▼
IPC channel: one request enum, one reply enum
```

- The channel is a named pipe. The host creates the server end **before**
  spawning the child, under a name unique to that host process, and passes the
  name at spawn (argv or environment). The child connects. Accept exactly one
  client; where the platform allows, refuse remote clients. Never route logging
  through it — see §5.

- It is an `interprocess` local socket with a namespaced name: a named pipe on
  Windows, an abstract socket on Linux, a socket file under `/tmp` on macOS. The
  name is the host's pid and a counter, so a socket file a crash leaves behind
  never collides with a later run. A connection accepted from the non-blocking
  listener is switched to blocking: macOS hands the listener's mode down to it,
  and the first write would fail with `EAGAIN`.

- Child death is observed as the pipe closing. The pipe is still a byte stream,
  so messages need framing.

- One request enum and one reply enum:

  | Request                                           | Reply                                                                                                                                       |
  | ------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------- |
  | `Ping`                                            | `Pong`                                                                                                                                      |
  | `Start { state }`, the host's state if it has one | `Started { mouse_capture, state, reset }`; `Undecodable(why)` when the state matches the app's type yet doesn't decode, the app not started |
  | `Event`, `Tick`                                   | `Done(Outcome { quit, dirty, state, recorded })`; at the tick a new generation takes over, `Reloaded { state }`                             |
  | `BuildView(Rect)`                                 | `View(ViewNode)`                                                                                                                            |
  | `Load { guest }`, a rebuilt component (§4.4)      | `Loading`; never reaches the component                                                                                                      |
  | `Describe { state }`, for reading a trace (§7)    | `Described { fingerprint, app }`: the app as JSON                                                                                           |
  | any request the app crashed on (§4.3)             | `Recovered { state }`                                                                                                                       |
  | any request whose answer is over a frame's 16 MiB | `TooLarge`: the answer is dropped, and the subprocess keeps running                                                                         |

  An outcome carries the state bytes only when they changed (§2.2), and
  `recorded` when a recorded signal did (§7).

- The subprocess's `stdin` is set to null at spawn, so it can't read the host's
  keystrokes. Its `stdout` and `stderr` are piped to the host, which logs each
  line through the framework logger (§5), tagged as the child's: `stdout` at
  `info`, `stderr` at `debug`. Never left inherited, which would draw over the
  TUI. Never pointed at the log file directly, which would bypass the §5 lock.

- The harness installs a panic hook that logs through the framework logger.

- The subprocess loads the component when `Start` arrives — compiling it takes
  seconds, so `Start` has its own timeout (60 s) — and hands every request to
  `handle`. Compiled components go through `wasmtime`'s compilation cache, so an
  unchanged component compiles once. It serves on a thread of its own, outside
  the app's async runtime: `wasmtime` runs the component's stdio on a runtime of
  its own, and one can't start inside another. The guest lets the render effect
  run by polling its local executor, where a native run yields to tokio.

### 4. Hang & crash protection

Three independent failure modes. None of the three mechanisms below substitutes
for another.

#### 4.1 Inside a guest call

```rust
// at Engine construction, and a thread that calls engine.increment_epoch() every 10 ms
config.epoch_interruption(true);

// per call, and before instantiating, which runs the component's start-up code
store.set_epoch_deadline(50);       // 500 ms
```

Epoch interruption, not fuel: the budget is wall-clock time, what the frame-call
contract (invariant 6) is about, where fuel counts instructions and costs a
check on every one. Cranelift inserts the check at every loop backedge and
function entry — a bare `loop {}` traps on budget exhaustion with no cooperation
required from the guest's own code. Not configured in `Engine::default()`; must
be set explicitly. The budget is far above any legitimate frame call, even in a
debug build, and well under the host's three-second reply timeout (§4.2), so a
runaway call is caught in the subprocess, which recovers (§4.3), rather than
losing the whole subprocess. The margin is for the recovery itself, and for a
reload: each instantiates a generation, checks it and starts it, every step
within a budget of its own. The store's initial deadline is 0, so instantiating
without setting one traps at once.

#### 4.2 Around the subprocess round-trip

A flat timeout on "did the subprocess respond to this request," independent of
§4.1, also covering the child connecting to the IPC pipe (§3), which has no
built-in timeout: 5 s to connect, 3 s per request, 60 s for `Start`, which
compiles the component — catches a hang in the harness code or in `wasmtime`
instantiation itself, neither of which a guest-call-scoped fuel/epoch budget can
see. No heartbeat mechanism: a heartbeat only proves the responding thread is
alive, not that a specific in-flight call will return (identical failure shape
to fuel exhaustion, without the hard bound) — do not build one.

#### 4.3 Recovery

A guest call that traps (a panic, the §4.1 budget) never propagates. The
subprocess drops the request, starts a new generation from the latest state and
answers `Recovered { state }`: from the component before the last reload while
the new one has answered fewer than 5 key presses or clicks, since the new code
is then the likely cause, else from a new instance of the same component. Ticks,
view requests and mouse moves don't count: they would let the previous component
go within a second without having proved anything. The drafts' `drive()` loops
used `?` and exited the host process on a trap.

A lost subprocess (the pipe closed, a §4.2 timeout, a malformed message, or the
child exiting) is a different case: the whole child is gone, previous generation
included. Kill it if still alive, reap it, log why, and respawn it in the
background on a fresh pipe, starting from the outer host's state (§2.2). Never
reconnect to it. Drop the in-flight call; never retry it.

Both count as restarts, limited Erlang/OTP-style: at most 3 within any 10 s.
Beyond that the host stops the app until the next successful rebuild, which
starts it again and clears the count, as does a successful reload. A persistent
run also sets its state trace aside (§7). While the app isn't running, the host
keeps its last frame on screen with a notice line at the bottom, and Ctrl+C
quits, since the app's own quit key can't be reached.

A failed rebuild (`build_and_load` returning `Ok(None)`/`Err`) already leaves
the previous generation's binding untouched — the same pattern §4.3's fix needs
to extend to in-flight traps, not a new mechanism.

### 10. Glossary

**Subprocess** — the framework-controlled child process that hosts `wasmtime`,
between host and guest.
**Trap** — a wasm execution fault (OOB memory access, fuel/epoch exhaustion)
caught as a Rust `Result::Err`.
**Fuel** — a per-call instruction budget `wasmtime` decrements and checks at
compiled backedges.
**Epoch** — a wall-clock-driven alternative to fuel; host increments a counter
on a timer, guest checks it.

## Examples and Interactions

An edit puts an infinite loop in `on_tick`. The epoch deadline traps the call,
the generation is discarded, and the previous one keeps running ([D5.1](#d51),
[D5.3](#d53)). If the subprocess itself dies instead, it is respawned in the
background from the host's copy of the state ([D5.8](#d58)).

## Drawbacks

- A frame call that is legitimately slow is treated as hung: by contract, no
  frame-loop call may take more than a few milliseconds ([D5.5](#d55)).

## Alternatives

Each decision below states what was decided, the alternatives considered, the
reasoning, and the consequences. Its status is one of: **accepted**, decided and
in scope for v1; **deferred**, out of v1, structurally preserved; **reserved**,
shape fixed, capability unbuilt; **unverified**, rests on an unchecked claim.
Superseding a decision means adding a new one rather than editing the old; the
rejected alternatives are the record's main value.

### Domain 4: Process split

wasm alone can't safely recover if the wasmtime-hosting code itself hangs or
crashes — only a process boundary can, not a thread. A framework-controlled
subprocess hosts it.

#### D4.1

**A framework-controlled subprocess hosts `wasmtime`, not the outer host process
directly** (accepted)

The process the user launches owns the terminal and never runs `wasmtime`
itself. It spawns a small, framework-authored child process; that child loads
and calls into the app's compiled `logic` module.

##### Alternatives considered

- **Run `wasmtime` in-process, synchronously on the render loop's own thread** —
  what every draft built so far actually does. Simplest, but every guest call
  blocks rendering and input for its duration, and a guest trap or a harness
  hang has no isolation from the host process beyond the sandbox itself.
- **Run `wasmtime` on its own background thread of the same process** — removes
  the blocking problem above, and removes the IPC layer entirely. Logging is no
  longer a reason to prefer a subprocess over this, now that
  [Domain 6](005-logging.md#domain-6-log-separation)'s shared tagged file exists
  — a thread can write to it with exactly the same discipline a separate process
  can. Where it still falls short: a thread that hangs can't be safely killed
  and recovered, for the same reason [D5.1](#d51) already rules out
  `TerminateThread`-class operations for a single call — only the whole process
  can be torn down cleanly, taking the render loop with it. And a hard crash
  anywhere on that thread, including inside `wasmtime`'s own native runtime code
  (trusted host code the wasm sandbox doesn't cover), takes the whole process
  down regardless.

##### Reasoning

Logging doesn't motivate this split — conceded directly, not hedged: once app
and framework logs both land in one shared, tagged file
([Domain 6](005-logging.md#domain-6-log-separation)), a thread writes to it
exactly as safely as a separate process does; being in a different OS process
buys nothing extra there. What a thread genuinely cannot provide is
*safe kill-and-recover*: a stuck or corrupted thread can't be terminated without
risking the same heap/lock corruption D5.1 already rules out, and a hard crash
in trusted host code sharing that thread's address space — `wasmtime`'s own
runtime, not the sandboxed guest — takes the whole process down with it
regardless. A separate process is the only thing that contains either failure
without also killing the render loop.

##### Consequences

This is the one decision in this record without a working draft behind it, and
its justification narrowed on review: not built for logging's sake, but
specifically for the crash/hang-containment property a background thread can't
match. Every wasm-framework worktree built and live-tested so far runs
`wasmtime` fully in-process, synchronously; moving it into a subprocess (or even
just a background thread, which would still need D5.2's timeout without being
able to act safely on it) is real remaining work, tracked in the SPEC.

#### D4.2

**The IPC channel is a dedicated named pipe, reserved exclusively for the
protocol** (accepted)

Host and the subprocess talk over a named pipe, carrying
`on_tick`/`handle_event`/`build_view` requests and responses. The host creates
the server end *before* spawning the child, under a name unique to that host
process, and hands the child the name at spawn (argv or environment). The child
connects. Nothing but the protocol is ever written to it. It is an
`interprocess` local socket with a namespaced name: a named pipe on Windows, an
abstract socket on Linux, a socket file under `/tmp` on macOS.

##### Alternatives considered

- **The child's own stdin/stdout, via `Stdio::piped()`** — what this decision
  originally said. It needs no platform-specific code, and the host sees
  end-of-file for free when the child exits. Rejected: it makes the child's
  stdout the protocol stream, so any stray `println!` or `dbg!` in the harness —
  hand-written code, exactly where such a slip happens — silently corrupts the
  protocol. It also forced [D6.4](005-logging.md#d64) to rule out
  `inherit_stdio()` for that reason, tying the app's logging design to how the
  pipe was wired.

##### Reasoning

A dedicated channel removes a whole class of failure: the protocol stream is no
longer a function of what the process happens to print. The child's own stdio
can then be decided on its merits ([D4.4](#d44)) instead of being load-bearing.
This keeps [D6.1](005-logging.md#d61)'s four destinations separate by
construction rather than by discipline.

##### Consequences

The cost is platform-specific code: the standard library has no portable named
pipe, so Windows and Unix each need a backend (a crate that wraps both is an
option). A named pipe also has a *name* another local process could try to
connect to, so the host creates it first, accepts exactly one client, and where
the platform allows refuses remote clients. A socket file outlives a crash; the
name is the host's pid and a counter, so one left behind never collides with a
later run. A connection accepted from the non-blocking listener is switched to
blocking, since macOS hands the listener's mode down to it. Child death is still
detected for free — the host sees the pipe close — and the byte-stream nature is
unchanged, so messages still need framing. Waiting for the child to connect has
no built-in timeout; see [D5.2](#d52).

#### D4.3

**Rendering and terminal ownership stay in the outer host, even with a
subprocess in the picture** (accepted)

Adding a subprocess doesn't change [D2.3](007-dev-runtime.md#d23): the
subprocess has no TTY, renders nothing, and only ever relays data the outer host
turns into terminal output.

##### Reasoning

Stated explicitly because it would be easy to assume "the subprocess is where
the app runs" implies "the subprocess is where the app is drawn." It doesn't —
the subprocess's only job is hosting `wasmtime` and relaying calls over the IPC
channel.

#### D4.4

**The subprocess's stdin is null; its stdout and stderr are piped to the host
and logged** (accepted)

The child's stdin is set to null at spawn, so it can never read keys the host's
input reader owns. Its stdout and stderr are piped to the host, which reads them
line by line and writes each line to the shared log through the framework logger
([D6.3](005-logging.md#d63)), tagged as the child's: stdout at `info`, stderr at
`debug`. The harness also installs a panic hook that logs through the framework
logger, so a panic is recorded at its own level rather than as stderr text.

##### Alternatives considered

- **Leave them inherited** — the default when stdio isn't piped. The child would
  share the host's terminal: a stray `println!` would draw over the TUI (the bug
  [D6.2](005-logging.md#d62) already documents), and an inherited stdin would
  let the child read keystrokes the host's input reader is meant to own.
- **Set stdout and stderr to null** — what this decision originally said. Every
  byte reaching the log file then goes through one writer discipline, but
  whatever the process prints outside the logger is lost: a stray `println!` or
  `dbg!`, and crash messages the runtime prints itself (an abort, a stack
  overflow), which a panic hook cannot catch. Rejected: losing that output costs
  more than relaying it.
- **Point stdout/stderr at the log file** — keeps the same output for free, but
  those writes bypass the lock [D6.3](005-logging.md#d63) requires every writer
  to hold, so a line could interleave with another process's.

##### Reasoning

The pipes are neither the terminal nor the IPC channel, so
[D6.1](005-logging.md#d61)'s destinations stay separate; relaying through the
host keeps D6.3's discipline, since the host turns each line into one locked
write. stderr carries `dbg!`, `eprintln!` and the runtime's own messages alike,
with nothing to tell them apart, so it is logged as a whole at `debug`.

##### Consequences

The host runs two reader threads per child. Output from an abort or a fault is
captured too, so a child that dies that way still leaves its last words in the
log. Relayed lines travel separately from the child's own logger lines, so their
order relative to each other is not guaranteed.

#### D4.5

**The protocol is one request enum and one reply enum; replies say whether to
repaint, and carry state only when it changed** (accepted)

Every message the host sends is a variant of one request enum (ping, start with
the host's state, event, tick, build view, and later load a rebuilt component,
[D4.7](007-dev-runtime.md#d47), and describe a state, [D8.6](010-cli.md#d86)),
and every answer a variant of one reply enum, including `Reloaded` when a new
generation takes a tick's place and `Recovered` when the app crashed on a
request ([D5.3](#d53)). Two replies say what couldn't be done without losing the
subprocess: `Undecodable` to a start whose state matches the app's type yet
doesn't decode ([D8.5](006-persistence.md#d85)), and `TooLarge` in place of an
answer over a frame's 16 MiB, which is dropped. The replies to an event or a
tick carry whether the app asked to quit, a *dirty* flag, and the new state
bytes only if they changed, with whether a recorded signal changed
([D3.11](006-persistence.md#d311)). The flag is set by the guest's `track_view`
render effect, as natively: a signal the view reads changed, so the host
repaints. State changes are wider: the guest encodes the app after each call and
sends the bytes when they differ from the last ones it sent.

##### Alternatives considered

- **One message type per call** — a pair of types each for tick, event and view.
  Rejected: one enum per direction keeps a single framing and a single match on
  each side.
- **State bytes on every reply** — simplest, and what
  [D3.3](007-dev-runtime.md#d33) first implied. Not chosen: most ticks change
  nothing, and the host only needs a new generation when there is one.
- **State sent when the dirty flag is set** — rejected: the flag only covers
  signals the view reads, so a change to any other signal would never reach the
  host and a respawn would lose it.

##### Reasoning

Natively, a signal write schedules the render effect rather than running it,
which is why the run loop yields before asking whether to repaint. The guest has
the same executor, so it yields the same way before reading the flag, or the
flag lags one call behind.

##### Consequences

The guest encodes the app after every event and tick, which is cheap for a
TUI-sized state. The first slice runs the app natively in the child, so the
protocol is exercised before `wasmtime` enters it.

### Domain 5: Hang & crash protection

Two independent layers for a hung guest or subprocess, one honest limit neither
removes, a third failure mode — a hung rebuild — isolated from the UI and
bounded, and a limit on how often a crashing app is restarted.

#### D5.1

**Epoch interruption bounds a guest call with no cooperation from the guest**
(accepted)

`wasmtime`'s epoch interruption (`Config::epoch_interruption`, and a thread that
advances the engine's epoch every 10 ms) traps a guest call that runs past its
deadline, 500 ms, set before every call and before instantiating, which runs the
component's start-up code. The trap is recovered from like any other
([D5.3](#d53)). It traps — even a bare `loop {}` with nothing in it, since the
compiler (Cranelift) inserts the check at every loop backedge, not at some
cooperative checkpoint the guest author has to call.

##### Alternatives considered

- **Fuel** (`Config::consume_fuel` and a per-call budget) — what this entry left
  open beside epochs. Rejected: it counts instructions, where the contract
  ([D5.5](#d55)) is about time, and it costs a check on every instruction where
  an epoch is only checked at backedges and function entries.
- **Cooperative heartbeats from app code** — rejected outright. A heartbeat only
  proves the thread emitting it is alive, not that a specific call will ever
  return (a heartbeat thread can run forever alongside a guest call that never
  finishes — the same shape as the fuel-exhaustion case this decision solves,
  but without a hard bound). It also requires instrumentation from a third-party
  app author that can't be assumed or enforced.
- **OS-level thread termination** of a hung call —
  `TerminateThread`/`pthread_cancel`-class operations are documented as unsafe
  to rely on; they can leave process state (locks, heap) corrupted rather than
  cleanly recovered.

##### Reasoning

This is the property that decided [D2.1](007-dev-runtime.md#d21). It's genuinely
inherent to wasm's execution model (compiled backedge checks), not available to
either native-dylib alternative without inventing an equivalent from scratch.

##### Consequences

`Engine::default()`, what the drafts used, has neither configured; it has to be
set explicitly. 500 ms is far above any legitimate frame call, even in a debug
build, and well under the host's three-second reply timeout ([D5.2](#d52)), so a
runaway call is caught inside the subprocess, which recovers, before the host
gives the whole subprocess up. The store's initial deadline is 0: without one
set before instantiating, the component traps in its own start-up code.

#### D5.2

**A flat timeout on the subprocess round-trip is a second, independent layer**
(accepted)

Host applies a timeout to "did the subprocess respond to this request," separate
from and in addition to D5.1. The same ceiling applies to the child connecting
to the IPC named pipe in the first place ([D4.2](#d42)), since waiting for that
connection has no built-in timeout of its own: 5 s to connect, 3 s per request,
and 60 s for `Start`, which compiles the component.

##### Alternatives considered

- **1 s per request** — what this entry originally said. Rejected: a recovery or
  a reload instantiates a generation, checks it and starts it, each step within
  [D5.1](#d51)'s 500 ms budget, on top of the call that trapped. One second
  could run out on a healthy subprocess, which the host would then kill.

##### Reasoning

D5.1 only guards execution *inside a wasm call*. It says nothing about a hang in
the subprocess's own harness code, or in `wasmtime` instantiation itself —
failure modes that have nothing to do with the guest. This layer catches those.
It's deliberately dumb (a flat ceiling, not a smarter heuristic) for the same
reason D5.5 is: there's no reliable signal available from outside a process that
distinguishes "still working" from "stuck," cooperative or not.

##### Consequences

A timeout marks the subprocess lost ([D5.8](#d58)). One second is generous for a
frame call, but it bounds how long the host waits on a stuck subprocess before
showing its notice.

#### D5.3

**A trap must be caught at each call site and turned into "discard this
generation," never propagated to `main`** (accepted)

A guest trap — a panic, or [D5.1](#d51)'s deadline — means "this generation is
bad," never "the host process exits." The subprocess drops the request and
starts a new generation from the latest state: from the component before the
last reload while the new one has answered fewer than 5 key presses or clicks,
since the new code is then the likely cause, else from a new instance of the
same component. It answers `Recovered` with that generation's state.

##### Alternatives considered

- **Go back on any crash after a reload**, however much later — what was built
  first. Rejected: a crash an hour after a reload put the app back on code the
  sources no longer hold, silently, until the next save.
- **Count every answered request** — rejected: ticks, view requests and mouse
  moves come many times a second, so the previous component would be let go
  before the new code had been tried at anything.

##### Reasoning

The sandbox in D2.1/D5.1 prevents a trap from corrupting host memory or hanging
— it does not, by itself, make recovery automatic. Every wasm draft built so far
calls
`logic.on_tick.call(...)?`/`handle_event.call(...)?`/`build_view.call(...)?`
with the error-propagating `?` operator, which unwinds straight out of the host
loop. A trap today still exits the whole process — cleanly, via a normal error
return, instead of via undefined behavior, but it still exits. wasm makes
graceful recovery *possible*; this decision is what would make it actual.

##### Consequences

The previous component is kept until the next reload, so going back is one
instantiation. A recovery counts toward [D5.9](#d59)'s limit, so a generation
that traps on every request doesn't loop forever.

#### D5.4

**A failed module load keeps the previous generation running** (accepted)

If a rebuilt module fails to load — a build error, the D2.2 signature-mismatch
case, or the D3.4 wire-schema mismatch — the currently-loaded generation keeps
running untouched. A failed load never leaves the app without logic: only
crashing too often stops it ([D5.9](#d59)).

##### Reasoning

This is already how every wasm and dylib draft's reload logic works
(`build_and_load` returning `Ok(None)`/`Err` leaves `logic` unassigned, so the
previous binding stays in scope) — stated here explicitly because D5.3 depends
on the same pattern existing for in-flight traps, not just failed reloads.

#### D5.5

**No attempt is made to distinguish "slow but legitimate" from "hung" inside a
frame call** (accepted)

Any `on_tick`/`handle_event`/`build_view` call that exceeds a short, fixed
budget is treated as a bug, full stop — not diagnosed further, not given the
benefit of the doubt.

##### Alternatives considered

- **Heartbeat-based liveness** — already rejected in D5.1 for the same
  underlying reason.
- **CPU-usage sampling** to distinguish "burning CPU productively" from
  "spinning uselessly" — doesn't actually resolve the ambiguity; both look
  identical from outside (100% CPU, no response). Useful only as a diagnostic
  ("spinning" vs "deadlocked, ~0% CPU"), never as the basis for the kill
  decision itself.

##### Reasoning

Telling apart a legitimately slow computation from a true infinite loop from
outside the call is not reliably decidable in general. The way out is a
contract, not a smarter detector: a TUI frame call has no legitimate reason to
take more than a few milliseconds — it's producing a screen of text, not doing
heavy computation — so any overrun is a contract violation by definition,
whichever of D5.1/D5.2 catches it.

#### D5.8

**A subprocess that dies, hangs or breaks the protocol is killed and respawned
in the background, never reconnected** (accepted)

Any IPC failure on a request — the pipe closing, a [D5.2](#d52) timeout, a
malformed message — or the child exiting marks that child as lost. The host
kills it if it is still alive, reaps it, logs why, drops the in-flight call
without retrying it, and spawns a replacement on a fresh pipe in the background,
starting from the host's copy of the state ([D3.3](007-dev-runtime.md#d33)). The
render loop keeps running meanwhile, on its last frame ([D5.10](#d510)), so the
interruption lasts only as long as the respawn. A component built during it is
kept, and handed to the new subprocess once it runs.

##### Alternatives considered

- **Reconnect to the same child** — a child that lost its connection while still
  alive is in an unknown state; the listener accepts exactly one client
  ([D4.2](#d42)); and after a timeout the channel can't be trusted, since a late
  reply would be read as the answer to the next request.
- **Retry the in-flight call on the new child** — an event that crashed one
  child crashes the next one the same way.

##### Reasoning

One recovery path covers every way a child can fail, and it is cheap because the
state lives in the host. This is distinct from [D5.3](#d53): a trap is caught
inside the child, which keeps its previous generation and stays connected; a
lost connection means the whole child, previous generation included, is gone.

##### Consequences

Without a limit, a state or a module that crashes the child on start would be
respawned forever; [D5.9](#d59) sets it.

#### D5.9

**At most 3 restarts in 10 seconds, then the app stops until the next rebuild**
(accepted)

A recovery ([D5.3](#d53)) and a respawn ([D5.8](#d58)) both count as restarts.
Beyond 3 within any 10 seconds, the host stops restarting, logs why, and waits:
the next successful rebuild starts the app again with the count cleared, as a
successful reload also clears it. A persistent run sets its state trace aside
then ([D8.5](006-persistence.md#d85)).

##### Alternatives considered

- **Erlang/OTP's default**, 1 restart in 5 seconds — the precedent this follows,
  too strict while editing: a couple of crashes while trying a change would stop
  the app.
- **Restart forever** — a module or state that crashes on start would spin the
  child, and the log, without end.

##### Reasoning

This is OTP's restart intensity: a supervisor that sees too many restarts in a
window gives up and escalates. Here the escalation is the developer: what fixes
an app that keeps crashing is a code change, so a rebuild is what starts it
again.

#### D5.10

**While the app can't answer, its last frame stays with a notice, and Ctrl+C
quits** (accepted)

While a subprocess is respawning or the app is stopped, the host keeps drawing
the last view the app built, with a line at its bottom saying which: restarting,
or stopped until the next rebuild. Input doesn't reach the app then, except
Ctrl+C, which quits the host.

##### Alternatives considered

- **A blank screen or an error page** — loses what the app showed, which is
  often what explains the crash.
- **Leave quitting to the app's own key** — it can't be reached while the app
  isn't running, which leaves killing the terminal.

### Domain 10: Forward compatibility

#### D10.3

**Multithreading and async events need the host loop restructured, using
patterns already proven elsewhere in this codebase** (deferred)

The host loop as built (`drive()`, every wasm/dylib draft) is one synchronous
`while` loop on one thread — rebuild check, event poll, tick, render,
sequentially. The rebuild step blocked it in the drafts and no longer does
([D5.6](007-dev-runtime.md#d56)); each request to the subprocess still does, for
up to [D5.2](#d52)'s timeout.

##### Reasoning

Not a consequence of choosing wasm, a subprocess, or IPC — this codebase already
has the opposite pattern elsewhere: `termoxide_event`'s input reading runs on
its own background thread, and the hot-lib-reloader draft's rebuild watcher
already runs via `std::thread::spawn`, decoupled from its main loop. It's
specifically the wasm/dylib-framework hosts that didn't carry that pattern over
for their rebuild step.

If anything, the subprocess in [Domain 4](#domain-4-process-split) makes this
easier, not harder: a pipe-based IPC channel (a named pipe, per [D4.2](#d42)) is
exactly what async runtimes like `tokio` are built around, where today's
in-process wasm call is a plain blocking function call with no async story of
its own. `wasmtime` also has a directly relevant built-in option, but it takes
more than turning on async. Cooperative yielding needs all of:
`Config::async_support(true)` and calling the guest via `.call_async()`;
`Config::consume_fuel(true)` with fuel actually supplied to the store; and
`Store::fuel_async_yield_interval(...)` set to a yield interval. `async_support`
and `.call_async()` alone do not make a guest yield — without periodic yielding,
a compute-bound guest simply blocks the executor for the duration of a future
poll.

The yield interval and the total fuel budget are two separate settings, and only
one of them is a hang bound: the interval makes a long call yield back to the
executor periodically and resume, while exhausting the *total* budget
([D5.1](#d51)) still traps. So hang protection and async-friendliness share the
same fuel accounting, but they are configured separately and answer different
questions — "let other tasks run" versus "stop this call."

Hang protection settled on epoch interruption ([D5.1](#d51)). Its async
counterpart, `Store::epoch_deadline_async_yield_and_update`, yields at the
deadline instead of trapping, so with it the hang bound would have to be counted
separately.

## Prior art

None.

## Unresolved questions

Unverified, to check before relying on:

1. Whether `wasmtime`'s cooperative async yielding composes cleanly with the
   epoch budget in §4.1. It needs `Config::async_support(true)` +
   `.call_async()`, and `Store::epoch_deadline_async_yield_and_update(...)` in
   place of the trap — yielding and the budget would then have to be counted
   separately, since an exhausted deadline no longer traps. Reasoned from
   documented behavior, not yet built or tested here.

## Future work

Out of v1, but foreclosed unless one specific thing already decided is followed
([Domain 10](007-dev-runtime.md#domain-10-forward-compatibility)):

| Capability                       | Discipline required now                                                                                                          | Ref          |
| -------------------------------- | -------------------------------------------------------------------------------------------------------------------------------- | ------------ |
| Async / multi-threaded host loop | Host↔subprocess communication is pipe-based IPC, not a direct in-process call, already the shape async runtimes are built around | [D4.2](#d42) |
