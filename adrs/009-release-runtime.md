---
feature: release-runtime
start-date: 2026-09-30
status: draft # draft | accepted | rejected | deferred | superseded by NNN
author: ciznia
related-issues:
  - https://github.com/TermOxide/ADRs/pull/2
  - https://github.com/TermOxide/TermOxide/pull/196 # the original HTML record
  - https://github.com/TermOxide/TermOxide/pull/235
---

# Release runtime

## Summary

How a release build runs the app: `logic` linked natively into the host, with
the build profile as the switch. A release binary has no `wasmtime` call, no
subprocess, no IPC, no epoch and no guest build; it ships the log file
([005](005-logging.md)) and persistence ([006](006-persistence.md)).

It runs the contract of [003](003-app-contract.md).

ADRs [004](004-serialization.md) to [010](010-cli.md) come from one record of 57
decisions, `D1.1` to `D10.3`, first recorded on 2026-09-30 as the hot-reload
record: HTML pages and a separate spec in the framework repository
(TermOxide/TermOxide#196). They were converted to the format of
[ADR 001](001-adr-process.md) and split by what each part applies to. Each
decision keeps its ID.

## Motivation

Hot reload is the dev loop, not a distribution mechanism
([D1.1](007-dev-runtime.md#d11)). A shipped binary is never edited again, so the
machinery that protects a running app from its next reload protects nothing
there, and would cost a `wasmtime` runtime, a separate `.wasm` artifact and a
subprocess for a program that only ever has one generation ([D1.5](#d15)).

## Detailed design

What the implementation must do. When something here looks arbitrary, the
decision behind it in [Alternatives](#alternatives) says why. The § numbers are
the sections of the original spec, shared across ADRs 003 to 010.

### 8. Release builds

The build profile is the switch: `cargo run` hot reloads, `cargo run --release`
links `logic` natively into the host. `run_app!` expands in the app's own crate
and branches on `cfg(debug_assertions)`, so a custom profile counts as release
exactly when it turns them off. A release binary has no `wasmtime` call, no
subprocess, no IPC, no epoch and no guest build (§§3, 4, 6). It keeps two
things:

- **The log file** (§5): the framework's and the app's `log` records go straight
  to the run's file, tagged as before; with no child, there are no
  `[framework:child]` lines and no piped stdout/stderr. Only the app's own lib
  is tagged `[app]` there: the records of its dependencies are written from
  `warn` and tagged as the framework's, where a dev run logs them from `debug`
  as the app's.
- **Persistence** (§7), when the run persists: the app is encoded with its
  fingerprint (§2.3) after every recorded change, natively, and appended to the
  same trace. The bytes are the ones a guest would write, so `termoxide dump`
  reads a release trace, and a dev run can start from one. A crash ends a
  release process, so there is no crash loop to set a trace aside (§4.3).

`termoxide_hot_reload` stays a dependency in both profiles: Cargo can't select a
dependency by profile, and a feature someone has to pass when shipping is what
the profile switch avoids. A release build compiles `wasmtime` and drops it at
link time, as code nothing calls.

```rust
// wasm_app!(expr) expands to this, kept or dropped by the compiler, not the macro:
#[cfg(target_arch = "wasm32")]
const _: () = { /* the `handle` export, over the app built with `expr` — §2.1 */ };
#[cfg(not(target_arch = "wasm32"))]
#[doc(hidden)]
pub fn __termoxide_app() -> impl HotApp { expr } // what a release `run_app!` runs
```

`HotApp` is `App + Clone + Serialize + DeserializeOwned + 'static`: the app
contract of [003](003-app-contract.md) with the encoding bounds of
[004](004-serialization.md).

The target still picks the export: the `.wasm` is only ever built for `wasm32`.
Native linking needs no named-symbol export or runtime resolution: once `logic`
is just another crate in the same compilation graph, a release `run_app!` runs
the app from that hidden function through termoxide's own `run_with_app(app)`,
the loop a native app already runs. Naming the app's lib from `main.rs` takes
the crate's name, which only a proc macro reads (`CARGO_PKG_NAME`): `run_app!`
stays a `macro_rules!` macro, whose `cfg` is read in the app's crate, and asks
`termoxide_hot_reload_macros` for the lib's path only. A lib its `[lib]` table
renames isn't found. A release run traces the app after every event and tick
that changed a recorded signal.

There is no hot reload of an optimized build: a dev loop on an optimized `logic`
would need its own switch, and isn't wanted for now.

`logic`'s `[lib] crate-type` must list both `cdylib` (the artifact the dev path
loads) and `rlib` (so the native host can depend on it as an ordinary crate) —
not a new pattern; the hot-lib-reloader draft already uses the equivalent dual
declaration (`["rlib", "dylib"]`) for the same reason, one level native.

The app author's source is identical in both cases: one `impl App`, one
`wasm_app!` call. The `cfg` branching is entirely internal to the macro's
expansion. Both sides are built.

## Examples and Interactions

The app author's source is the same in both profiles: one `impl App` and one
`wasm_app!` call ([D3.6](#d36)). `cargo run` hot reloads it and
`cargo run --release` links it natively.

## Drawbacks

- A release build still compiles `wasmtime` and drops it at link time, since
  Cargo can't select a dependency by profile (§8).
- A crash ends a release process: nothing contains it the way the dev runtime's
  subprocess does ([D1.5](#d15)).

## Alternatives

Each decision below states what was decided, the alternatives considered, the
reasoning, and the consequences. Its status is one of: **accepted**, decided and
in scope for v1; **deferred**, out of v1, structurally preserved; **reserved**,
shape fixed, capability unbuilt; **unverified**, rests on an unchecked claim.
Superseding a decision means adding a new one rather than editing the old; the
rejected alternatives are the record's main value.

### Domain 1: Scope of the hot-reload system

#### D1.5

**Release builds compile `logic` directly into the host binary; only the log
file and persistence ship** (accepted)

A finished, distributed app links `logic` natively into one binary alongside the
host/render loop ([D3.6](#d36)) — no `wasmtime` call, no subprocess, no IPC, no
epoch, no guest build. Everything that exists to answer "how do I see my edit
without losing state or restarting" stays out; a shipped binary is never edited
again, so there's nothing left to protect against mid-reload. Two things ship,
because they serve a finished app too: the log file
([Domain 6](005-logging.md#domain-6-log-separation)), with the framework's and
the app's records written straight to it, and persistence
([Domain 8](006-persistence.md#domain-8-state-persistence)) when the run
persists ([D8.7](006-persistence.md#d87)), the app encoded natively with its
fingerprint and appended to the same trace.

##### Alternatives considered

- **Ship the same wasm+subprocess architecture in release too** — one code path
  throughout, but it pays sandbox indirection, a runtime dependency on
  `wasmtime`, a separate `.wasm` artifact to distribute, and the whole
  generation-management apparatus
  ([Domain 5](008-fault-isolation.md#domain-5-hang--crash-protection)) for a
  program that will only ever have one generation, forever.
- **Ship none of it** — what this entry first said. Rejected: a finished app
  still needs somewhere to log, and keeping its state between runs is as useful
  to its users as to its author.
- **The log file only** — leaves persistence to each app, which would write its
  own encoding of the state the framework already knows how to keep.

##### Reasoning

Follows directly from [D1.1](007-dev-runtime.md#d11) — hot reload is explicitly
the dev loop, not a distribution mechanism. Shipping its machinery anyway would
quietly reintroduce the production cost this record otherwise avoids, with no
corresponding benefit once there's no reload happening. The log file and the
trace don't depend on any of that machinery: they are files the host writes,
whichever process runs the app.

##### Consequences

A release trace holds the bytes a guest would have written, so `termoxide dump`
([D8.6](010-cli.md#d86)) reads it, and a dev run can start from one. A crash
ends a release process, so no crash loop sets its trace aside
([D8.5](006-persistence.md#d85)): a state that crashes the app on start does so
on every run, until `TERMOXIDE_FRESH=1` or a new state type.

Worth flagging as a separate, legitimate question rather than folding it in
here: whether the framework wants crash isolation *in production*, independent
of hot-reload — so a bug in the app's own code can't take the whole terminal
session down. None of Domain 5 is scoped for that; it's entirely about reload
generations. If that's ever wanted, it needs its own decision, not a reuse of
this one. See [D3.6](#d36) for the mechanism that makes switching between the
two paths free for the app author.

### Domain 3: The app contract (ABI)

#### D3.6

**The same source runs either path: the build profile picks hot reload or
native, the target picks the export** (accepted)

The app author's source never changes between dev and release — one `impl App`,
one `wasm_app!` call, one `run_app!`. `cargo run` hot reloads;
`cargo run --release` links `logic` natively into the host. `run_app!` expands
in the app's own crate and branches on `cfg(debug_assertions)`, so a custom
profile counts as release exactly when it turns them off. `wasm_app!` expands to
the wasm export machinery (the rest of this domain) when compiled for `wasm32`,
and natively to a hidden function returning the app, which a release `run_app!`
runs through termoxide's own `run_with_app(app)`.

##### Alternatives considered

- **Switch on the target alone**, the native branch generating nothing — what
  this entry first said, so that an optimized `logic` could still be hot
  reloaded. Rejected: the executable is always native, so the target can't tell
  `run_app!` which path to run, and the switch would have to be set by hand.
- **A cargo feature** (say `native`) turned on when shipping — explicit, and an
  optimized build could still hot reload. Rejected: someone has to remember to
  pass it, where `--release` is what shipping already means.
- **A `--cfg` flag through `RUSTFLAGS`** — the feature's trade-off, easier to
  forget, and it rebuilds every dependency.

##### Reasoning

Cargo doesn't tell a crate its profile; `debug_assertions` is what code can see
of it, and `run_app!` sees the app's, not the framework's. Native linking needs
no named-symbol export or runtime resolution — once `logic` is just another
crate in the same compilation graph, the hidden function is all the host needs.

##### Consequences

There is no hot reload of an optimized build. `termoxide_hot_reload` stays a
dependency in both profiles, since Cargo can't select a dependency by profile: a
release build compiles `wasmtime` and drops it at link time, as code nothing
calls. Naming the app's lib from `main.rs` takes its crate name, which only a
proc macro reads (`CARGO_PKG_NAME`): `run_app!` stays a `macro_rules!` macro,
whose `cfg` is read in the app's crate, and asks `termoxide_hot_reload_macros`
for the lib's path only. A lib its `[lib]` table renames isn't found. `logic`'s
`crate-type` needs to list both `cdylib` (the artifact the dev path loads) and
`rlib` (so the native host can depend on it as an ordinary crate) — not a new
risk: the hot-lib-reloader draft already uses the equivalent dual declaration
(`["rlib", "dylib"]`) for the same reason, one level native rather than wasm.
Both are built.

## Prior art

- The hot-lib-reloader draft's dual `crate-type` declaration
  (`["rlib", "dylib"]`), which `logic`'s `cdylib` and `rlib` mirror one level
  native (§8).

## Unresolved questions

Whether the framework wants crash isolation in production, independent of hot
reload; that would need its own decision ([D1.5](#d15)).

## Future work

Hot reload of an optimized build would need its own switch, and isn't wanted for
now (§8).
