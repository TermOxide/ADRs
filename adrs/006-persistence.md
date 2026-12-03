---
feature: persistence
start-date: 2026-09-30
status: draft # draft | accepted | rejected | deferred | superseded by NNN
author: ciznia
related-issues:
  - https://github.com/TermOxide/ADRs/pull/2
  - https://github.com/TermOxide/TermOxide/pull/196 # the original HTML record
  - https://github.com/TermOxide/TermOxide/pull/217
  - https://github.com/TermOxide/TermOxide/pull/234
---

# Persistence

## Summary

How the app's state survives a full restart of the host. Persistence is opt-in
and chosen at run time: a persistent run appends the app's state, encoded as in
[004](004-serialization.md), to a trace, `state.bin`, one entry per change of a
recorded signal, and the next run starts from the last entry. A signal's type
says whether its changes are recorded ([D3.11](#d311)). A trace that can't be
read, or whose state crashed the app, is set aside. `termoxide dump` prints a
trace
([010](010-cli.md)).

Both runtimes ship it: the dev runtime ([007](007-dev-runtime.md)) and the
release runtime
([009](009-release-runtime.md)).

ADRs [004](004-serialization.md) to [010](010-cli.md) come from one record of 57
decisions, `D1.1` to `D10.3`, first recorded on 2026-09-30 as the hot-reload
record: HTML pages and a separate spec in the framework repository
(TermOxide/TermOxide#196). They were converted to the format of
[ADR 001](001-adr-process.md) and split by what each part applies to. Each
decision keeps its ID.

## Motivation

A reload alone never loses state. Persistence exists for surviving a full
restart of the host process itself, and in a release build for keeping the
app's state between runs (§7).

## Detailed design

What the implementation must do. When something here looks arbitrary, the
decision behind it in [Alternatives](#alternatives) says why. The § numbers are
the sections of the original spec, shared across ADRs 003 to 010.

### 2. Core types

- A signal's type says whether its changes are recorded in the state trace (§7):
  `Signal<T>` is `Signal<T, Recorded>`, and `Signal::new(v).unrecorded()` gives
  a `Signal<T, Unrecorded>`, for state that changes too often to be worth an
  entry each time. The mode is the type the app stores the signal as, for its
  whole lifetime: state is restored by rebuilding each signal from its value, so
  nothing kept on the signal itself would survive.

### 7. Persistence

```rust
// main.rs
termoxide_hot_reload::run_app!(persistent).await
```

- Opt-in, layered on the base transport. A reload alone never loses state —
  persistence exists only for surviving a full restart of the host process
  itself, and in a release build for keeping the app's state between runs (§8).

- Whether a run persists is read at run time, first match wins:
  `TERMOXIDE_PERSIST=0` or `1`, then `persist = true` or `false` in
  `config.toml` in `termoxide/<app>/` (next to the trace and the logs), then the
  app's default — `run_app!(persistent)`, or `persistent = true` under
  `[package.metadata.termoxide]` for an app run through `termoxide run` (§8.1).
  Someone who downloaded a release build changes it without recompiling.
  `TERMOXIDE_FRESH=1` starts one run from a clean state; the config file has no
  such key, which would start every run fresh. The app's argv is never read: it
  belongs to the app.

- No new encoding step beyond §2.2: the same opaque bytes already crossing the
  reload boundary are what gets written to disk, fingerprint included (§2.3).

- A **state trace**, not a single snapshot: `state.bin` in `termoxide/<app>/`,
  next to the logs (§5) — fixed, not pid-keyed, so a freshly started host finds
  what the previous one wrote. It starts with the line
  `termoxide state trace 1`, then a header naming the app's manifest directory,
  then one `postcard` entry `{ at, state }` (milliseconds since the Unix epoch,
  the state bytes) per change of a recorded signal (§2). Each run starts a new
  trace with the state the app started from, written beside the old one and
  renamed over it, then appends; the next run starts from the last entry. An
  entry cut short by a host killed while writing it is skipped. A state the last
  entry already holds adds none, so a reload or a restart that changed nothing
  leaves no entry.

- One run of an app traces at a time: it holds a lock on `state.lock`, beside
  the trace, until it exits. A second run would replace the first one's trace
  under it, so it warns and keeps nothing.

- A trace that isn't one, or whose last state fails to decode, is renamed
  `state.bin.unreadable` and the app starts afresh. Only that: a run that fails
  to start for another reason, a timeout say, ends with its error and leaves the
  trace alone. When the app stops for crashing too often (§4.3), its trace is
  renamed `state.bin.crashed`, so the next run doesn't start from the state that
  crashed it. A trace saved by another state type resets the app (§2.3), and the
  run's own trace replaces it.

### 10. Glossary

**State trace** — the file a persistent run appends the app's state to, one
entry per recorded change (§7).

## Examples and Interactions

An app opts in with `run_app!(persistent)`, or `persistent = true` under
`[package.metadata.termoxide]` when it runs through `termoxide run`. Someone
running it overrides that with `TERMOXIDE_PERSIST=0` or `persist = false` in its
`config.toml`, or starts one run afresh with `TERMOXIDE_FRESH=1` (§7). A signal
that changes too often to be worth an entry each time is stored as
`Signal::new(v).unrecorded()` (§2).

## Drawbacks

- One run of an app traces at a time: a second run started meanwhile warns and
  keeps nothing (§7).

## Alternatives

Each decision below states what was decided, the alternatives considered, the
reasoning, and the consequences. Its status is one of: **accepted**, decided and
in scope for v1; **deferred**, out of v1, structurally preserved; **reserved**,
shape fixed, capability unbuilt; **unverified**, rests on an unchecked claim.
Superseding a decision means adding a new one rather than editing the old; the
rejected alternatives are the record's main value.

### Domain 3: The app contract (ABI)

#### D3.11

**A signal's type says whether its changes are recorded** (accepted)

`Signal<T, R = Recorded>`: a change to a recorded signal adds an entry to a
persistent run's state trace ([D8.4](#d84)), a change to an `Unrecorded` one
doesn't, though its value still goes wherever the state goes and the next
recorded entry includes it. `Signal::new` is the only constructor and makes a
recorded signal; `.unrecorded()` and `.recorded()` turn a handle into the other
type. The guest tells the two kinds of change apart by also encoding the app
with every unrecorded signal written as `()`.

##### Alternatives considered

- **A field on the signal, set at creation** — what was asked for first.
  Rejected: state is restored by rebuilding each signal from its value, so a
  field that isn't serialized is lost at every reload, restart and persisted
  start.
- **The field, serialized next to the value** — survives a restore, but the
  restored state carries the old flag, so changing it in the source would only
  take effect after a fresh start.
- **A generic constructor, `Signal::with_mode::<R>(value)`** — works, but a
  second way to make a signal; `new` stays the one entry point, the mode a step
  after it.
- **A runtime switch to record a signal for a few lines** — discussed, not
  built: the mode is read from the app's field type when the app is encoded, so
  it can't change at run time without keeping a value outside the type, which a
  reload would reset.

##### Reasoning

The mode has to outlast a signal rebuilt from its value, and the only thing that
does is the code: the type the app stores the signal as. Rust picks a type's
default parameters where a type is named, so `impl Signal<T>` is the recorded
one and `Signal::new` needs no annotation.

##### Consequences

The mode holds for the field's whole lifetime: a handle turned into the other
type still writes to the same signal, recorded or not as the app's field says.
Both kinds serialize the same way and deserialize through the same code, so
marking a signal unrecorded doesn't change the state fingerprint
([D3.7](004-serialization.md#d37)).

### Domain 8: State persistence

Surviving a full host restart, not just a reload — and why it costs nothing
extra on top of Domain 3's encoding.

#### D8.1

**Persistence is opt-in, layered on the base transport, never a separate
design** (accepted)

A reload alone never loses app state — state lives in host for the whole process
lifetime, untouched by swapping `logic`. Persistence exists only for the case a
reload can't cover: restarting the *host* process itself, which happens when
non-`logic` code changes — and, in a release build, for keeping the app's state
between runs ([D1.5](009-release-runtime.md#d15)). The app's `main` opts in with
`run_app!(persistent)`, which the person running it can override ([D8.7](#d87)),
and `TERMOXIDE_FRESH=1` starts one run from a clean state, which then replaces
the trace.

##### Reasoning

Confirmed live across every transport drafted: killing the host process outright
mid-session and starting a fresh one restores exactly where the previous run
left off, under a new pid, without any change to the app's own code.

#### D8.2

**For wasm and dylib, persistence adds no new encoding step** (accepted)

A persistent run reads the same opaque byte blob
([D3.3](007-dev-runtime.md#d33)) from its state trace on startup and writes it
there after every recorded change ([D8.4](#d84)). No new trait bound, no
app-side derive beyond what D3.2 already required.

##### Alternatives considered

- **hot-lib-reloader's persistence story**, for comparison — there, host holds a
  live, un-encoded, real Rust `S` value in-process (that's the whole point of
  that transport). Persistence is the *first* point encoding is needed at all,
  so it does need a new `Serialize + DeserializeOwned` bound and an app-side
  derive that wasn't otherwise required.

##### Reasoning

Both wasm and dylib already pay the "state must be bytes" cost on every single
call, for the live reload boundary itself (D3.2) — for a completely different
reason than persistence. Persistence just writes those same bytes to a file
instead of into guest memory. There's no new *encoding* to add — but the
snapshot must carry the state-schema fingerprint from
[D3.7](004-serialization.md#d37), because a file written by an older build
outlives the process that wrote it and is exactly where a changed state type
gets misread.

#### D8.3

**The snapshot path is fixed, not pid-keyed** (accepted)

One path per app, deterministic, not derived from the running process's pid:
`state.bin` in `termoxide/<app>/`, next to the logs
([D6.5](005-logging.md#d65)).

##### Reasoning

The entire point is finding the file across a pid change — a freshly started
host (a new pid, after the restart persistence exists to survive) has to be able
to locate what the *previous* process wrote. A pid-keyed path would defeat the
purpose.

#### D8.4

**A run keeps a trace of every recorded change, not one snapshot** (accepted)

`state.bin` starts with the line `termoxide state trace 1` and a header naming
the app's manifest directory, then holds one `postcard` entry `{ at, state }` —
milliseconds since the Unix epoch, the state bytes — per change of a recorded
signal ([D3.11](#d311)). Each run starts a new trace with the state the app
started from, written beside the last run's and renamed over it, then appends to
it; the next run starts from the last entry. Each trace covers one run, however
long.

##### Alternatives considered

- **One snapshot, replaced on every change** — what was built first. Rejected:
  when a state makes the app crash, the snapshot shows where it ended up, not
  how it got there.
- **The last N changes, or a size cap** — bounded, but a long run's beginning is
  lost, and one run's trace is already bounded by how long the developer runs
  it.

##### Reasoning

A trace answers the question persistence raises once a state misbehaves: what
happened before. Recording only recorded signals keeps it to the changes a
developer cares about, so a tick count doesn't add ten entries a second.

##### Consequences

An entry cut short by a host killed while appending is skipped when reading. The
first entry of a run is written beside the old trace and renamed over it, so a
host killed then leaves the previous trace whole. Every entry holds the state's
fingerprint ([D3.7](004-serialization.md#d37)), so a trace can span a change of
state type.

#### D8.5

**A trace that might crash the app, or can't be read, is set aside, never loaded
again** (accepted)

When the app stops for crashing too often ([D5.9](008-fault-isolation.md#d59)),
its trace is renamed `state.bin.crashed`, so the next run doesn't start from the
state that crashed it. A file that isn't a trace, or a trace whose last state
fails to decode, is renamed `state.bin.unreadable` and the app starts afresh.
Only that: the guest answers such a start with `Undecodable`
([D4.5](008-fault-isolation.md#d45)), and a run that fails to start for another
reason ends with its error and leaves the trace alone. A trace saved by another
state type resets the app ([D3.7](004-serialization.md#d37)), and the run's own
trace replaces it. One run of an app traces at a time, holding a lock on
`state.lock` beside the trace: a second run warns and keeps nothing.

##### Alternatives considered

- **Set the trace aside whenever the app fails to start from it** — what was
  built first. Rejected: a start that timed out compiling, or a subprocess that
  never connected, cost a trace that was fine.
- **Let two runs of an app both trace** — what was built first. Rejected: the
  second run renames its trace over the first one's, which then appends to a
  file no run will find.
- **Delete a bad trace** — loses what would explain the crash.
- **Keep starting from it** — a state that crashes the app on start would stop
  it again on every run.
- **Keep the old trace aside when the state type changes too** — not chosen:
  going back to the old type is rare, and the reset is already what a reload
  does.

#### D8.7

**Whether a run persists is read at run time: environment, then config file,
then the app's default** (accepted)

First match wins: `TERMOXIDE_PERSIST=0` or `1`; then `persist = true` or `false`
in `config.toml` in `termoxide/<app>/`, next to the trace and the logs
([D8.3](#d83)); then the app's default, `run_app!(persistent)` or
`persistent = true` under `[package.metadata.termoxide]` for an app run through
`termoxide run` ([D3.12](010-cli.md#d312)). The same order holds in both
profiles. `TERMOXIDE_FRESH=1` stays environment-only. The app's argv is never
read.

##### Alternatives considered

- **The app's default only**, in `run_app!` or the manifest — rejected: someone
  who downloaded a release build has neither, and couldn't change it without
  recompiling.
- **Flags on the app's own binary**, such as `--persist` — rejected: argv
  belongs to the app, and a framework flag can collide with its own CLI or take
  an argument it expected.
- **Reserved flags**, such as `--termoxide-persist`, removed before the app sees
  argv — works, but surprises an app that parses its own arguments.
- **The `TERMOXIDE_HOT_RELOAD_*` names** the variables had at first — renamed:
  they now apply to a release build, where nothing hot reloads.

##### Reasoning

A config file is what a user who downloaded an app expects to edit, and lives
where the app's other files already are. The environment comes first because
it's the narrower choice: one run, one shell, without touching what every run
reads.

##### Consequences

`FRESH` has no config key, which would start every run fresh. The `termoxide`
CLI owns its own argv, so its `--persist`, `--no-persist` and `--fresh` set the
variables for the run and come first.

## Prior art

None.

## Unresolved questions

None.

## Future work

None.
