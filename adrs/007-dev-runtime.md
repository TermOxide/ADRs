---
feature: dev-runtime
start-date: 2026-09-30
status: draft # draft | accepted | rejected | deferred | superseded by NNN
author: ciznia
related-issues:
  - https://github.com/TermOxide/ADRs/pull/2
  - https://github.com/TermOxide/TermOxide/pull/196 # the original HTML record
  - https://github.com/TermOxide/TermOxide/pull/210
  - https://github.com/TermOxide/TermOxide/pull/212
  - https://github.com/TermOxide/TermOxide/pull/214
---

# Dev runtime

## Summary

How a dev build swaps the app's `logic` into the running TUI: what hot reload is
for, the wasm transport, the checks a new generation passes, rebuilding on save,
and the WASI capabilities the app keeps. A hot-reloaded app implements the
framework's own `App` trait ([D3.1](#d31)); `logic` compiles to a
`wasm32-wasip2` component run by `wasmtime`, a save rebuilds it on its own
thread, and the new generation takes over at a tick. Keeping the host alive when
that generation hangs or crashes is [008](008-fault-isolation.md).

It runs the contract of [003](003-app-contract.md), with the state encoded as in
[004](004-serialization.md). Not yet built: the WASI filesystem and network
capabilities (§6), and validating a module before loading it.

ADRs [004](004-serialization.md) to [010](010-cli.md) come from one record of 57
decisions, `D1.1` to `D10.3`, first recorded on 2026-09-30 as the hot-reload
record: HTML pages and a separate spec in the framework repository
(TermOxide/TermOxide#196). They were converted to the format of
[ADR 001](001-adr-process.md) and split by what each part applies to. Each
decision keeps its ID.

## Motivation

The app author's dev loop: edit `logic`, save, and see the change in the
already-running terminal, without restarting the process and, as long as the
state type's shape is unchanged, without losing in-memory state ([D1.1](#d11)).
It's not about speed: reload latency is dominated by `cargo build`, which is not
sub-second, so no specific number should be promised anywhere derived from this
ADR.

| Question                                                       | Answer                                                                                                                                                                                                                                                                                                          |
| -------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Which transport: native dylib, wasm, or hot-lib-reloader?      | **wasm.** All three were drafted and live-tested to the same contract; wasm won on failing safe on a function-signature mismatch and bounding a guest's infinite loop, with no cooperation required from the guest, neither of which either native form gets for free. [Domain 2](#domain-2-transport-why-wasm) |
| Does the sandbox mean giving up filesystem, network, or stdio? | **No.** Those properties come from wasm's execution model, not from capability restriction; WASI is configured permissively by default. [Domain 7](#domain-7-capability-policy-wasi)                                                                                                                            |

## Detailed design

What the implementation must do. When something here looks arbitrary, the
decision behind it in [Alternatives](#alternatives) says why. The § numbers are
the sections of the original spec, shared across ADRs 003 to 010.

### 1. Invariants

1. No host code, no FFI, no manual export list on the app side — a single macro
   invocation generates the rest.
2. **The guest never touches the terminal.** Rendering, raw mode, and the
   alternate screen are owned exclusively by the outer host process, on every
   transport.
3. **An ABI mismatch is a caught error, never undefined behavior and never
   silent misdecoding.** Two separate checks, neither sufficient alone: the
   function-signature check (§2.1) and a wire-schema version check (§2.3). A
   stale build loading against a newer host must fail cleanly and recoverably.
4. **State crosses the boundary as opaque, generically-encoded bytes.** Host
   never decodes it; only the guest ever holds a real, typed value.
5. **Capabilities (filesystem, network, stdio) are granted permissively, not
   withheld by default.** The sandbox's safety properties don't depend on
   capability restriction.

### 2. Core types

`wasm_app!(expr)` builds the app with `expr` and exports it.

- The guest runs the reactive runtime itself, on a local executor. It tells the
  host a repaint is due with a dirty flag on its replies (§3), set by
  `track_view`'s render effect once the guest has yielded to let it run.

Host-side, the whole config surface is the app's crate itself — no per-app
function pointers, no per-app type parameter. Its `cdylib` declares the app; its
executable, if it has one rather than running through `termoxide run` (§8.1),
only calls `run_app!()`, or `run_app!(persistent)` (§7), which captures the
crate's manifest directory to build the guest from (§2.4):

```rust
// lib.rs, a `cdylib` + `rlib`
termoxide_hot_reload::wasm_app!(Counter::default());

// main.rs, the host, inside a tokio `LocalSet`
termoxide_hot_reload::run_app!().await
```

#### 2.1 Export names and signature checking

The guest is a `wasm32-wasip2` component with two exports and one import:

```wit
world guest {
  enum level { error, warn, info, debug, trace }
  import log: func(level: level, message: string);
  export handle: func(request: list<u8>) -> result<list<u8>, string>;
  export wire-schema: func() -> u64;
}
```

`handle` takes a `postcard`-encoded request of the protocol (§3) and returns the
encoded response, so the subprocess forwards the pipe's messages unchanged.
`wire-schema` is the protocol's fingerprint (§2.3). `log` carries the app's log
records (§5). The drafts' core-module exports (`state_ptr`, `output_ptr`,
`memory`, one per call) have no counterpart.

Resolve every export via a typed function
(`Instance::get_typed_func::<Params, Results>(&mut store, NAME)`, or
`wasmtime::component`'s equivalent, checked against the WIT types). This
validates the requested signature against the module's actual declared type at
load time and returns `Err` on a mismatch — do not resolve exports any other
way. This checks **function types only**. It says nothing about the meaning of
the bytes passed through linear memory: a stale guest can keep identical
function signatures while changing tag tables, line encoding, buffer sizes or
state layout, and both sides will decode successfully into wrong values. That is
what §2.3 is for; this check is half of invariant 3, not all of it. With a
single `handle`, it covers that one signature: every argument is bytes anyway.

#### 2.4 Guest build

The guest compiles against `termoxide`, `termoxide_event` and
`termoxide_rendering` with `default-features = false`: their `terminal` feature
(on by default) holds `crossterm`, the renderer, the input reader and the run
loop, none of which build for WASI. What remains is the `App` trait, `ViewNode`
and the event types. CI's `wasm` leg builds every changed crate that way for
`wasm32-wasip2`, except the e2e tests.

`termoxide_hot_reload` has two explicit features: `host` for the executable
(terminal side, pipe, log file, `wasmtime`, building the guest) and `guest` for
the component (running the app, its executor, its logger); ungated code is the
protocol both share. The app's lib is a `cdylib` + `rlib` with a `guest` feature
that enables the crate's. Before taking the terminal over, the host runs
`cargo build --lib --target wasm32-wasip2 --no-default-features --features guest`
on the app's manifest and takes the `.wasm` from cargo's JSON output; rebuilding
on save reuses this.

### 4. Hang & crash protection

#### 4.4 The rebuild step itself

```rust
// the fix: never call this inline in the render/event loop
std::thread::spawn(move || {
    let output = Command::new("cargo").args(["build", ...]).output();
    // ... send result back to the host loop via a channel, same shape
    // as the existing notify-based file-watcher channel
});
```

A `notify` watcher on the app's `src/` and its manifest triggers a rebuild. It
starts before the first build, so an edit saved during it makes another, and it
watches the crate's resolved path, which is where macOS reports changes. Only
edits count (a file created, removed, renamed or written): building reads every
source, so counting reads or metadata changes would rebuild forever. Changes are
batched until the sources stay quiet for 200 ms. The rebuild must run
`cargo build` on its own background thread, never inline in the host loop — the
same pattern `termoxide_event`'s input reading and the hot-lib-reloader draft's
rebuild watcher already use. §4.1 and §4.2 don't cover this case (no cooperative
checkpoint exists inside `cargo` to instrument, and there's no subprocess
abstraction wrapping a one-shot build invocation), so this is its own, simpler
mechanism: isolate the wait, not bound it.

**This is not, by itself, a complete fix.** Moving the wait off the main thread
keeps the host loop (rendering, input, ticking) responsive even if the build
never returns — but the `cargo build` child process itself would still be
running, unbounded, on that background thread. Two more pieces bound it:

- **A kill timeout** of 10 minutes — minutes, not milliseconds, since a real
  build can legitimately take a long time. On expiry, the build is killed
  outright and the failure reported through the shared log (§5), handled like an
  ordinary failed build: the running generation stays. On Unix a rebuild runs in
  a process group of its own, killed whole, since killing cargo alone leaves its
  compilers running; on Windows only cargo is killed. The host quitting kills a
  rebuild in flight the same way.
- **A single-in-flight guard** — one rebuild thread. A file save arriving while
  a rebuild is running makes one more build after it, never a second,
  overlapping `cargo build` competing for the same target directory and lock.

Cargo's output goes to the log, the terminal being the host's. A built component
reaches the subprocess as `Load`; it compiles there beside the running
generation and takes over at the next tick, from the latest state. One built
while a subprocess is starting is kept, and handed over once it runs.

Do not state a reload-latency number anywhere derived from this spec. Compile
time dominates, is not sub-second even in the best case, and is currently
unbounded in the worst case — background-threading the wait fixes UI
responsiveness, not that underlying fact.

### 6. Capabilities (WASI)

Configure permissively by default — this is a hang/crash/ABI-safety design, not
a sandboxing one (see [Domain 1](#domain-1-scope-of-the-hot-reload-system) for
the threat model this rests on).

```rust
WasiCtxBuilder::new()
    .preopened_dir("/", DirPerms::all(), FilePerms::all())   // adjust root per platform
    .inherit_network()                                        // preview2 WASI surface; base preview1 has no sockets
    .stdout(custom_sink) .stderr(custom_sink)                 // §5 — never .inherit_stdio()
```

Base WASI preview1 has no socket support at all; network access requires the
preview2/component-model surface, which is why the guest targets
`wasm32-wasip2`. Not yet wired into any draft — today's guests have zero
filesystem/network/env access because nothing is wired, not because anything is
deliberately withheld.

### 9. v1 scope

**In:** termoxide's `App` trait, `wasm_app!` macro-generated exports, the
`postcard`-encoded app value, signature-checked and wire-schema-checked reload
(§2.1, §2.3), opt-in persistence (§7).

**Out of v1, structurally preserved:**

| Capability                                        | What must be true now                                                                                                |
| ------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------- |
| Partial/diff-based redraw                         | State and view data cross as generic, opaque bytes — never a fixed per-field layout                                  |
| Backend-agnosticism (ratatui / crossterm / other) | Guest never depends on a terminal backend; ratatui's `Style`/`Rect` in `ViewNode` are stand-ins, to be replaced (§2) |
| Async / multi-threaded host loop                  | Host↔subprocess communication is pipe-based IPC, already the shape async runtimes expect                             |
| Component Model / WIT migration                   | Encoding is generic (`postcard` over any `Serialize` type), not hand-rolled per app                                  |

### 10. Glossary

**Generation** — one loaded version of the app's `logic` module; a reload
produces a new one.  
**Guest** — the app's `logic` compiled to a `wasm32-wasip2` component, running
inside `wasmtime`.  
**Host** — the outer, framework-owned process that owns the terminal.

## Examples and Interactions

The app author's side is the `App` implementation and one `wasm_app!` call, run
either from a `main.rs` calling `run_app!` or through `termoxide run` (§8.1);
the same source hot reloads in a dev build and links natively in a release one
(§8, [D3.6](009-release-runtime.md#d36)).

One edit, from save to screen:

```text
SAVE           file watcher (debounced) ──▶ rebuild logic

REBUILD        cargo build --target wasm32-wasip2
               success ──▶ load (D2.2 checks signature)   failure ──▶ keep current generation (D5.4)

PER CALL       host ──(IPC, D4.2)──▶ subprocess ──▶ wasmtime instance
               state crosses as postcard bytes (D3.2), host never decodes it (D3.3)
               an epoch deadline bounds the call (D5.1); a trap discards the generation (D5.3)

EVERY FRAME    build_view ──▶ ViewNode tree ──▶ host renders (D2.3 — guest never touches the terminal)
```

It interacts with the rest of the framework through:

- **Reactivity**: the guest runs the reactive runtime itself, on a local
  executor, and tells the host a repaint is due (§2).
- **Rendering**: the guest only builds a `ViewNode` tree; the host renders it,
  so the guest never depends on a terminal backend ([D2.3](#d23)).
- **Styling**: a style edit is a `logic` edit like any other, rebuilt and
  swapped the same way, not a separate style hot-patch path ([D1.4](#d14)).

## Drawbacks

- Reload latency is bounded by `cargo build`, a few seconds for a warm
  incremental rebuild, and only a ten-minute kill timeout in the worst case
  ([D1.1](#d11), [D5.7](#d57)).
- Every call pays the `wasmtime` dependency and a sandbox indirection, and
  `wasm32`'s 32-bit linear memory caps the whole guest at 4 GiB ([D2.1](#d21)).
- It protects against a buggy app, not a malicious one: the threat model is
  local and trust-at-download ([D1.2](#d12)).

## Alternatives

Each decision below states what was decided, the alternatives considered, the
reasoning, and the consequences. Its status is one of: **accepted**, decided and
in scope for v1; **deferred**, out of v1, structurally preserved; **reserved**,
shape fixed, capability unbuilt; **unverified**, rests on an unchecked claim.
Superseding a decision means adding a new one rather than editing the old; the
rejected alternatives are the record's main value.

### Domain 1: Scope of the hot-reload system

What "hot reload" means here, who it's for, and the one threat-model call that
every later domain in this record depends on.

#### D1.1

**Hot reload means the app author's dev loop, not a production distribution
mechanism** (accepted)

The target is: edit `logic`, save, and see the change in the already-running
terminal without restarting the process, and — as long as the state type's shape
is unchanged — without losing in-memory state
([D3.7](004-serialization.md#d37)). This is deliberately not a claim about speed
— reload latency is dominated by `cargo build`'s own compile time, which is not
sub-second. What's being delivered is "you don't lose your running app and its
state," not "this is fast." It is also not a distribution mechanism: not a way
to package and ship a finished app to someone else's machine, and not an answer
to "how do users install extensions" — this framework builds TUI apps from
scratch; it isn't a store or a runtime for apps that already exist.

##### Alternatives considered

- **Build hot-reload as the foundation of a distribution/installation system** —
  e.g. so a finished app could later be packaged and shipped to someone else's
  machine as a versioned, signed artifact, the way an extension marketplace
  would need.

##### Reasoning

Every domain in this record — the transport, the ABI, the process split, hang
protection — is sized for "the app author, iterating on their own machine."
Distribution is a different problem with a different threat model (see D1.2) and
a different cost structure; conflating the two would have made every decision
here more conservative than the dev loop actually needs.

##### Consequences

Reload latency is bounded by `cargo build`'s own compile time, not by anything
this design controls — a small incremental rebuild of just the `logic` crate is
typically a few seconds with dependencies already warm, but it is not
sub-second, and in the worst case only a ten-minute kill timeout bounds it
([D5.7](#d57)). Do not advertise a specific latency number anywhere downstream
of this decision.

#### D1.2

**Threat model is local and trust-at-download, not multi-tenant sandboxing**
(accepted)

The person running the host process and the person who wrote `logic` are, in the
cases this design optimizes for, either the same person or someone the user
chose to download code from. This is *not* a design for running arbitrary
untrusted code from strangers on shared infrastructure.

##### Alternatives considered

- **Capability-sandbox every app by default**, the way a remote multi-tenant
  code-execution platform would.

##### Reasoning

This is exactly the trust model a lot of shipped local extension ecosystems
already run under — Neovim plugins, tmux plugins, even `cargo`'s own build
scripts and proc-macros all execute arbitrary native code on every build, no
sandbox, no prompt. Choosing to run an app is the consent boundary; running it
doesn't need to re-litigate that boundary internally.

What this *doesn't* mean: an app still shouldn't be able to take the whole host
process down by accident. Protecting against a buggy-but-not-malicious app
([Domain 5](008-fault-isolation.md#domain-5-hang--crash-protection)) is a live
goal. Protecting against an app author who is actively trying to do harm is not.

##### Consequences

This is the decision every capability call in
[Domain 7](#domain-7-capability-policy-wasi) reduces to. It is also why
crash/hang containment (Domain 5) is framed as "don't let an honest bug take
down the host," not "don't let a malicious payload escape a sandbox."

#### D1.3

**Not restricting developer creativity is a first-class goal, not a
nice-to-have** (accepted)

Filesystem, network, and stdio access for the app author are treated as things
to *preserve*, not things the sandbox exists to take away. Where a decision
elsewhere in this record (wasm, a subprocess boundary) could be read as
restricting the app author, it is re-derived in
[Domain 7](#domain-7-capability-policy-wasi) to confirm it doesn't, before being
accepted.

##### Reasoning

The transport chosen in [D2.1](#domain-2-transport-why-wasm) happens to come
with a sandbox by default. That sandbox's capability restrictions are opt-in
from the framework's side ([D7.1](#domain-7-capability-policy-wasi)), not an
inherent limitation — the properties that actually motivated the transport
choice (hang protection, crash containment, portability) hold independently of
how permissively capabilities are configured.

#### D1.4

**Backend-agnosticism, multithreading, and async events are framework goals this
record doesn't block** (deferred)

The framework is meant to be backend-agnostic (ratatui, raw crossterm, or
another renderer, chosen by feature flag), multithreadable, and able to drive
async or multi-threaded event handling. None of that is built by this record —
but nothing decided here forecloses it either. See
[Domain 10](#domain-10-forward-compatibility) for where each currently stands.

##### Reasoning

The app-author boundary settled on in [Domain 3](#domain-3-the-app-contract-abi)
— guest computes data, host renders ([D2.3](#d23)) — is what keeps these open. A
guest that called a specific rendering backend's API directly would have
hard-wired every app to that backend; a guest that owned its own event loop
would have made "run the host loop on multiple threads" a much bigger rewrite.
Neither happened.

##### Consequences

The styling ADR's own D1.4 (TermOxide/TermOxide#177, `adr/style/scope.html`) —
"hot reload means whole-application dev reload, not a style watcher" — is a
forward reference to this record. A style edit is just a `logic` edit like any
other; it goes through the same rebuild-and-swap this whole document specifies,
not a separate style-specific hot-patch path.

That entry also estimates "a rebuild on the order of a second." Treat that
specific number as unverified against this record's own finding ([D1.1](#d11))
that reload latency is `cargo build`-dominated and not sub-second — the style
ADR's actual requirement (no dedicated style-file watcher) holds regardless of
the exact number, but the number itself shouldn't be repeated as a guarantee.

### Domain 2: Transport: why wasm

Three transports were drafted and live-tested end to end before this call was
made. This is what each one actually cost, and the one property that decided it.

#### D2.1

**wasm (via `wasmtime`) is the shipped hot-reload transport** (accepted)

`logic` compiles to a `wasm32-wasip2` component and runs inside a `wasmtime`
instance. A file save triggers a rebuild; the new module is loaded and swapped
in without restarting the host process.

##### Alternatives considered

- **`wasm32-unknown-unknown`**, the drafts' target — no WASI, so no std I/O:
  `println!` compiles and does nothing ([D6.4](005-logging.md#d64)).
- **`wasm32-wasip1`**, a core module with WASI, which the [D3.1](#d31) spike
  used — rejected: preview1 has no sockets, which [D7.1](#d71) needs.
- **Full process restart** (the naive approach) — kill the whole host process on
  every change, rebuild, respawn. This project's own earliest drafts
  (process-supervisor, watchexec-supervisor) worked exactly this way, with a
  blue/green output-file swap to dodge Windows' file lock on a running binary.
  It's the simplest possible mechanism, and the only one of the four options
  where the app visibly disappears from the terminal for the whole rebuild — the
  same `cargo build` duration every other option pays in the background, but
  spent with nothing running at all, instead of the previous generation staying
  up throughout.
- **dylib-view-swap** — `logic` builds as a native `cdylib`, loaded via
  `libloading`. Fastest at runtime (no sandbox indirection), but
  `libloading::Library::get` only checks that a symbol *name* exists, never that
  its signature matches — a stale build loaded against a newer host's
  expectations is silent undefined behavior, not a caught error. See D2.2.
- **hot-lib-reloader** — same native-dylib idea, but using the
  `hot-lib-reloader` crate's `#[hot_module]`/`hot_functions_from_file!`
  machinery instead of hand-rolled `libloading`. Real Rust types cross the
  boundary (same-toolchain trust), which is the cheapest possible app-author
  surface — but it inherits the same unchecked-signature risk as
  dylib-view-swap, and gets none of wasm's execution-level protections (D5.1).

##### Reasoning

All four were built or drafted to be compared on the same basis rather than on
convenience: does the app stay running, does a function-signature mismatch fail
safely, can a guest's infinite loop be bounded without its cooperation. Full
process restart loses the first property outright — every edit costs all
in-memory state, not just the rebuild time. Of the three that keep the process
alive, wasm won on properties that generalize past hot-reload itself: it fails
safe on a function-signature mismatch with zero extra code (D2.2 — the
byte-level schema needs its own check, D3.4), and it's the only one where a
guest's infinite loop can be bounded without any cooperation from the guest's
own code ([D5.1](008-fault-isolation.md#d51)). Both dylib forms would need
hand-built mitigations to match either property.

##### Consequences

The standing cost is the `wasmtime` dependency and a sandbox indirection
(linear-memory read/write instead of a direct pointer) on every call. Measured
against a typical TUI's actual workload — a handful of calls per frame, a few
hundred bytes to ~2KB of state each — this is noise next to terminal I/O itself,
not a load-bearing performance concern.

`wasm32`'s linear memory address space is 32-bit, which caps the whole guest —
the entire TUI app's in-memory state and working data, not just the hot-reload
machinery — at 4GiB. This is a hard architectural ceiling of the transport, not
a configurable limit, and it applies to any app built on this framework, not
just today's demos. It is nowhere close to binding today (this framework's own
wire-format buffers are kilobytes), but it is a real constraint this choice
accepts, not a hypothetical one.

#### D2.2

**An ABI-drift failure must be a caught error, not undefined behavior**
(accepted)

If the app's exported *function signatures* ever drift from what host expects —
a stale build, an in-flight ABI change — loading it must fail cleanly and
recoverably, never corrupt memory or crash silently. This covers function types
only; it says nothing about what the bytes passed through linear memory mean,
which is a separate check ([D3.4](#d34)).

##### Reasoning

`wasmtime`'s `Instance::get_typed_func::<Params, Results>` validates the
requested Rust signature against the module's actual declared type
*at load time* and returns `Err` on a mismatch (for a component,
`wasmtime::component`'s typed functions check the same against the WIT types) —
the surrounding reload logic already treats a load failure as "keep the
currently running generation, log the error"
([D5.4](008-fault-isolation.md#d54)). This is inherent to how `wasmtime`
resolves typed exports, not something built for this project.

The native-dylib alternatives have no equivalent:
`libloading::Library::get::<T>` is an unchecked `unsafe` cast from a symbol name
to a function-pointer type. A signature mismatch there means the call interprets
the wrong number or type of arguments off the stack.

##### Consequences

This is the deciding property in D2.1, and it is real but narrower than it first
looks. A change to an exported function's *signature* gets this safety net
automatically, on every app, with no per-change discipline required. A change to
what the *bytes* mean — a reordered tag table, a changed line encoding, a
different buffer capacity, an edited state type — does not: a stale guest can
keep identical function types while changing the meaning of everything that
crosses the boundary through linear memory, and both sides will decode
successfully into wrong values. That surface needs its own check ([D3.4](#d34)
for the framework's wire format, [D3.7](004-serialization.md#d37) for app
state). The comparison against the native-dylib options in D2.1 still stands —
they have *neither* check — but wasm gets one of the two for free, not both.

#### D2.3

**The guest computes data; only the host ever touches the terminal** (accepted)

`build_view` returns a description of what should be on screen (a `ViewNode`
tree). It never calls a rendering backend's API directly, never enters raw mode,
never owns the alternate screen. All of that lives in the host process,
unconditionally, on every transport.

##### Alternatives considered

- **Let the swapped code own terminal state directly** — cheaper to reach for
  terminal-level features, since the guest could just call the rendering library
  itself.

##### Reasoning

None of core wasm's capabilities include real terminal control (no
WASI-standardized terminal ioctl), so a wasm guest couldn't reach the terminal
directly without inventing a large, non-standard host-import surface
reimplementing the rendering backend's whole API as imports. More importantly:
if a reload swapped code that held partial raw-mode/alternate-screen state,
recovering from a crash mid-render would mean recovering the terminal's own
broken state, not just discarding a bad generation.

This also happens to be what makes backend-agnosticism possible at all
([D10.2](#d102)) — a guest that called one specific backend's API would
hard-wire every app to it.

##### Consequences

A trap or hang during `build_view` is atomic from the terminal's perspective:
host either has a complete new frame to draw, or an error and redraws the
previous one. There is no partially-rendered state possible, on any transport.

### Domain 3: The app contract (ABI)

What an app author actually writes, what crosses the boundary, and why there's
no hand-maintained wire format anywhere in it.

#### D3.1

**The app-author surface is termoxide's own `App` trait** (accepted)

A hot-reloaded app implements the same `App` trait as a native one —
`track_view`, `on_tick`, `handle_event(&self, Event) -> bool`,
`build_view(&self, Rect) -> ViewNode` — with its state in signals. No host code,
no FFI, no manual export list. A single macro invocation
(`wasm_app!(Counter::default())`, given how to build the app) generates every
low-level export from that implementation.

##### Alternatives considered

- **A dedicated `WasmApp` trait**, what this entry originally said: a state type
  plus three functions, `on_tick(&mut State)`,
  `handle_event(&mut State, Event) -> bool`,
  `build_view(&State, width, height) -> Vec<Line>`. Every hot-reload draft
  converged on it, which is what made comparing them on equal footing possible
  ([D2.1](#d21)). Rejected: it is a second programming model beside the
  framework's own, so an app written for hot reload would not be a TermOxide
  app.

##### Reasoning

A spike built the framework's own types for `wasm32-wasip1` and ran them in
`wasmtime`: the reactive runtime runs in the guest on a local custom executor, a
signal serializes as its value, and a view tree and the input events round-trip
through `postcard`, with the same bytes on `wasm32` and `x86_64`. What it ran
into were dependencies, not the model: `crossterm` doesn't build for WASI
([D3.8](#d38)), and ratatui's colours can't be decoded by `postcard`
([D3.5](004-serialization.md#d35)).

##### Consequences

The guest runs the reactive runtime itself, so signals, effects and memos keep
their native behaviour. The guest tells the host a repaint is due through a
dirty flag on its replies ([D4.5](008-fault-isolation.md#d45)), set by
`track_view`'s render effect once the guest has let it run. The spike ran on
wasip1; the guest now targets wasip2 ([D2.1](#d21)), where only the crates'
builds are checked so far.

#### D3.3

**The outer host holds the app's state as an opaque byte blob, and never
deserializes it** (accepted)

Only the guest ever decodes state into the app's real Rust type. The outer host
— the process that owns the terminal, not the subprocess
([D4.1](008-fault-isolation.md#d41)) — holds the `Vec<u8>`, passes it in on
every call, unexamined, and never needs a type parameter for the app's state at
all. It keeps the latest blob, and only that one, so a respawned subprocess
([D5.8](008-fault-isolation.md#d58)) starts from the host's copy rather than
from `Default`.

##### Alternatives considered

- **Keep the last few generations, between two and five** — what this entry
  originally said, so a state that keeps crashing the child could be stepped
  back to an earlier, stable one. Not chosen for now, to be revisited once there
  is data: a crash right after a reload already goes back to the previous
  *component* with the latest state ([D5.3](008-fault-isolation.md#d53)), which
  covers the common case, and a state that crashes every generation stops the
  app ([D5.9](008-fault-isolation.md#d59)), its persisted trace set aside
  ([D8.5](006-persistence.md#d85)). How often a state alone is the cause is not
  known yet.

##### Reasoning

This falls out of D3.2 rather than being separately designed: since encoding
already has to happen for the guest to receive its state at all, there's nothing
left for host to gain by also decoding it. The practical payoff shows up in
[D8.2](006-persistence.md#d82) — persisting that same opaque blob to disk needs
no new encoding step.

##### Consequences

The copy that matters lives in the process that survives a subprocess crash.
Every call that changes state therefore has to return the new blob to the host;
otherwise the host's copy lags behind and a respawn loses the difference. Only
those calls do: the guest compares the encoded app with the last blob it sent,
so a change to any of its signals counts, not only to those the view reads
([D4.5](008-fault-isolation.md#d45)).

#### D3.4

**A wire-schema fingerprint is checked before a generation is accepted, in
addition to the function-signature check** (accepted)

The guest exports `wire-schema`, a fingerprint of the protocol's request and
reply types ([D4.5](008-fault-isolation.md#d45)), which hold everything that
crosses the boundary as bytes: the event types, `ViewNode`, `Color`, the style.
The subprocess compares it against its own on every generation, before any
request, and a mismatch rejects the generation through the same path as a failed
rebuild ([D5.4](008-fault-isolation.md#d54)). The fingerprint is traced from the
types, never bumped by hand: a deserializer of our own builds a value of the
type again and again, each pass taking every enum it meets one variant further,
until every variant of every enum has been through. What it wrote down, each
struct's fields and each enum's variants in order, is hashed with 64-bit FNV-1a.

##### Alternatives considered

- **`serde-reflection`** to trace the types — what this entry originally said,
  and what was built first. Rejected: it only completes the enum it is asked
  for, so an enum nested in another type kept its first variant alone. Swapping
  two later variants, or changing one's payload, left the fingerprint unchanged,
  which is the silent misdecoding this check exists to catch.
- **Rely on `get_typed_func` alone** — what this entry originally said, on the
  grounds that a version export "would only improve the error message." That was
  wrong. Rejected: a function's type is not the schema of the bytes passed
  through linear memory.
- **A version number bumped by hand** — left open by this entry at first.
  Rejected: it rests on remembering to bump it at every change to any type that
  crosses, which is exactly the slip it exists to catch.
- **`std`'s hasher** for the fingerprint — rejected: its algorithm may change
  between Rust releases, and a fingerprint has to mean the same thing to every
  build.

##### Reasoning

A stale guest and a current host can agree on `on_tick(i32) -> i32` exactly
while disagreeing on what tag 3 means for `Color`, how a line is
length-prefixed, or how large the output buffer is. Both sides then decode
successfully into wrong values — no trap, no error, nothing for [D2.2](#d22)'s
check to see. Serialization formats make this worse, not better: `postcard` is
not self-describing, encoding structs positionally with no field names and enum
variants by discriminant, so reordering or inserting a variant decodes
*successfully* as the wrong one rather than failing.

Since host and guest are both built from the same shared abi crate, a stale
guest is simply one built against an older revision of it — which is precisely
the situation a hot-reload loop produces whenever the framework itself is
edited.

##### Consequences

This covers the framework's own types. It deliberately does not cover the app's
state type, which changes whenever the app author edits it and needs different
handling ([D3.7](004-serialization.md#d37)). For the native-dylib alternatives
([D2.1](#d21)) this check would have been the *only* safety net, since they have
no function-signature check either. A type the tracer can't build a value of,
one that validates what it decodes, has no fingerprint: a warning is logged and
its check is skipped.

#### D3.8

**The guest compiles against the framework's crates with
`default-features = false`** (accepted)

`termoxide`, `termoxide_event` and `termoxide_rendering` put the terminal —
`crossterm`, the renderer, the input reader and the run loop — behind a
`terminal` feature, on by default. Without it they leave the `App` trait,
`ViewNode` and the event types, which build for the guest's target
([D2.1](#d21)). CI builds every changed crate that way.

##### Alternatives considered

- **A separate `termoxide_core` crate** holding the app-facing types,
  re-exported from their old crates — drafted and rejected: it moved files
  across crates and gave every type a second home, for what a feature does in
  place.

##### Reasoning

`crossterm` doesn't build for WASI, and every app-facing type lived in a crate
that depended on it.

##### Consequences

The terminal-off build is a second configuration to keep compiling; CI's `wasm`
leg guards it, skipping the e2e tests and the hot-reload host, which are native
by design. ratatui stays a guest dependency, without `crossterm`, until
[D3.5](004-serialization.md#d35)'s stand-ins are replaced.

#### D3.9

**The component exports `handle`, carrying the encoded request, and its wire
schema** (accepted)

The guest's WIT world exports
`handle: func(request: list<u8>) -> result<list<u8>, string>` and
`wire-schema: func() -> u64` ([D3.4](#d34)), and imports
`log: func(level: level, message: string)` ([D6.4](005-logging.md#d64)).
`handle` takes a `postcard`-encoded request of the protocol
([D4.5](008-fault-isolation.md#d45)) and returns the encoded response, so the
subprocess forwards the pipe's messages to the component unchanged.

##### Alternatives considered

- **One export per call** (`start`, `event`, `tick`, `build-view`), what SPEC
  §2.1 listed for the core-module ABI. Each gets a typed signature check of its
  own ([D2.2](#d22)), at the cost of more WIT to keep in sync and a subprocess
  that translates every message. Rejected: every argument is bytes either way,
  so the typed check catches little.

##### Reasoning

The protocol already has one request enum and one reply enum; a component that
takes them whole leaves the subprocess nothing to know about the app, and the
guest reuses the same request handling as a native run.

##### Consequences

[D2.2](#d22)'s check covers `handle`'s signature only: what the bytes mean rests
entirely on the wire-schema check, [D3.4](#d34).

#### D3.10

**`termoxide_hot_reload` has two explicit features, `host` and `guest`**
(accepted)

`host` holds what the executable needs: the terminal side, the pipe, the log
file, `wasmtime` and building the guest ([D4.6](#d46)). `guest` holds what the
component needs: running the app and answering requests, its executor, its
logger. What neither gates is the protocol both share. The app's crate enables
`host` for its executable and `guest` for its `cdylib`.

##### Alternatives considered

- **One feature and its absence** (`guest` and `not(guest)`) — rejected: it
  doesn't say what the other side needs, where two named features state each
  process's needs.

##### Consequences

Built with neither feature, the crate is only the shared protocol, which also
builds for wasm; CI's `wasm` leg checks it.

### Domain 4: Process split

#### D4.6

**The host builds the app's component itself, and the subprocess loads it on
`Start`** (accepted)

The executable's `main` calls `run_app!()`, which captures the app crate's
manifest directory. Before taking the terminal over, the host builds the guest
with
`cargo build --lib --target wasm32-wasip2 --no-default-features --features guest`,
takes the `.wasm` path from cargo's JSON output, and hands it to the subprocess,
which loads the component when the protocol's `Start` arrives. Loading compiles
it, so `Start` gets a longer timeout than the other requests. The subprocess
serves on a thread of its own, outside the app's async runtime: `wasmtime` runs
the component's stdio on a runtime of its own, and one can't start inside
another.

##### Alternatives considered

- **The app author builds the component and passes its path** — simpler now, but
  every reload needs the host to rebuild the guest anyway; building it at
  startup is the same machinery run once.

##### Consequences

The executable runs only the host side: the app is declared once, in its
`cdylib`, and never runs natively during development. Cargo's errors reach the
terminal, since the build happens before the TUI starts. Startup pays the build
and the compilation of the component, a few seconds in debug, the compilation
only once per component: `wasmtime`'s compilation cache keeps it.

#### D4.7

**A rebuilt component compiles beside the running generation and takes over at a
tick** (accepted)

A watcher on the app's `src/` and manifest triggers a rebuild ([D5.6](#d56)).
The host hands the new component to the subprocess with `Load`, answered at
once; the subprocess compiles it in the background, beside the generation that
keeps answering, and at the first tick after it compiled starts it from the
latest state and replies `Reloaded` in that tick's place. A component that fails
to compile or start is logged, and the running generation stays.

##### Alternatives considered

- **Respawn the subprocess on the new component** — one path for reload and
  recovery, but every reload pays a new process and interrupts the app for the
  whole compilation.
- **Compile inside `Load`** — simpler, but the request would take seconds, past
  the reply timeout ([D5.2](008-fault-isolation.md#d52)), and the app would
  freeze meanwhile.

##### Reasoning

A tick is the one request the host sends whatever the user does, and its reply
already carries state, so the swap needs no message of its own: the new
generation's state is the tick's answer.

### Domain 5: Hang & crash protection

#### D5.6

**The rebuild step runs on its own background thread, never inline in the
render/event loop** (accepted)

A `notify` watcher on the app's `src/` and manifest triggers a rebuild, which
runs `cargo build` on a dedicated OS thread, its output going to the log. The
watcher starts before the first build, so an edit saved during it makes another,
and watches the crate's resolved path, which is where macOS reports changes.
Only edits count — a file created, removed, renamed or written — and changes are
batched until the sources stay quiet for 200 ms. The main host loop — rendering,
input, ticking — is never blocked waiting on it, regardless of how long the
build takes or whether it ever completes at all.

##### Alternatives considered

- **Run `cargo build` inline in the host loop** — what every wasm/dylib draft
  does today. The whole TUI freezes for the entire build duration, and hangs
  outright if the build itself hangs.
- **Count every file-system event** — rejected after it was tried: building
  reads every source, so the build's own reads triggered the next build,
  forever.

##### Reasoning

This is the exact pattern already proven elsewhere in this codebase, not a new
technique: `termoxide_event`'s input reading and the hot-lib-reloader draft's
own rebuild watcher both already run on a background thread, decoupled from
their main loop ([D10.3](008-fault-isolation.md#d103)). Applying the same
pattern to the wasm/dylib hosts' rebuild step is what actually delivers on
[D1.1](#d11)'s promise of not losing the running app to an edit — the app stays
up and responsive whether or not the rebuild ever finishes.

##### Consequences

This fixes the *symptom* — a frozen TUI — but not the underlying resource
question. A `cargo build` child process that genuinely hangs is still running,
stuck, forever, on that background thread; nothing here reaps it, bounds it, or
tells anyone it happened. D5.7 does.

#### D5.7

**A hung rebuild still needs its own kill timeout, and overlapping rebuilds need
preventing** (accepted)

The background thread in D5.6 has a flat ceiling of its own, 10 minutes —
minutes, not milliseconds, since a real build can legitimately take a long time
— after which the stuck `cargo build` child is killed outright and the failure
is surfaced to the shared log
([Domain 6](005-logging.md#domain-6-log-separation)), rather than left silently
running forever. On Unix a rebuild runs in a process group of its own, killed
whole: killing cargo alone leaves its compilers running. The host quitting kills
a rebuild in flight the same way. There is one rebuild thread: a file save
arriving while a rebuild is in flight makes one more build after it, never a
second, overlapping build competing for the same target directory and lock.

##### Alternatives considered

- **Leave a hung build running indefinitely** (the gap D5.6 leaves open by
  itself) — a stuck build becomes invisible rather than failing loudly: the app
  stays responsive, but the edit the user made simply never takes effect, with
  no signal anything is wrong.

##### Reasoning

Moving the wait off the main thread (D5.6) solves responsiveness, not resource
accumulation or diagnosability. Without a kill timeout, a genuinely stuck build
is silent forever instead of failing loudly; without a single-in-flight guard,
repeated saves during that stuck build would spawn additional overlapping
`cargo build` invocations, each competing for the same lock.

##### Consequences

The kill-then-report pattern is the same shape as
[D5.4](008-fault-isolation.md#d54) — a timed-out build should be treated
identically to a failed one, not as a new case. [D1.1](#d11) still refuses to
state a reload-latency number: the timeout bounds a hung build, not a slow one.

### Domain 7: Capability policy (WASI)

The sandbox in Domain 2 doesn't have to mean the app author loses filesystem,
network, or stdio. Both can be true at once, and it's worth being precise about
why.

#### D7.1

**WASI is configured permissively by default — filesystem, network, and stdio**
(reserved)

Filesystem via
`WasiCtxBuilder::preopened_dir("/", DirPerms::all(), FilePerms::all())`; network
via modern `wasmtime-wasi`'s socket support (`.inherit_network()` or explicit
permissions — this needs the preview2/component-model WASI surface, not base
preview1, which has no sockets at all, which is why the guest targets wasip2,
[D2.1](#d21)); stdio via the custom sink from [D6.4](005-logging.md#d64), never
`inherit_stdio()`. Practically the same freedom a native dylib would have had.

##### Reasoning

Fuel/epoch interruption ([D5.1](008-fault-isolation.md#d51)) and linear-memory
isolation are properties of wasm's *execution model* — Cranelift-inserted
checks, the sandbox's own memory boundary — and hold regardless of what
capabilities the guest is granted. Portability and the ABI fail-safe
([D2.2](#d22)) are equally unaffected. None of the properties that motivated
[D2.1](#d21) depend on capabilities being restricted, so there was no reason to
withhold them by default and every reason not to, per [D1.3](#d13).

##### Consequences

Marked reserved, not accepted: the shape (WASI wired, configured permissively)
is decided, but only stdio is wired, to the sink. Today's guests have no
filesystem, network or environment access because nothing else is wired, not
because anything is deliberately withheld.

#### D7.2

**Capability sandboxing against a malicious author is explicitly out of scope**
(accepted)

What's given up by D7.1: a genuinely malicious app, once given real filesystem
and network access, can do real damage. That's a known and accepted consequence,
not an oversight.

##### Reasoning

Directly follows from the threat model in [D1.2](#d12) — this was already
decided, not a new tradeoff being introduced here. Going permissive on
capabilities is just following through on it consistently rather than
accidentally reintroducing a sandbox story nobody asked for.

### Domain 9: Static analysis & tooling

What the wasm ecosystem could buy back against its own runtime cost — most of it
already sitting in the dependency tree, unused.

#### D9.1

**`wasm-tools`/`wasmparser` introspection validates a rebuilt module before
loading** (deferred)

Before `Instance::new` is even attempted, inspect the freshly built module's
import/export table directly — catch a malformed or unexpected module with a
purpose-built error message, enforce a size or import-allowlist budget in CI, or
lint a `logic` crate that tries to import something host never exposes.

##### Reasoning

`wasmparser`, `wasm-compose`, and `wit-parser` are already transitive
dependencies of `wasmtime` — visible compiling in every build log across every
wasm draft in this project, without ever being asked for directly. Adopting this
costs nothing in new dependencies, only integration work. No comparable tooling
exists for introspecting a native dylib's export table with the same ergonomics
or standardization.

#### D9.2

**A typed WIT interface is a future option, not the v1 wire format** (deferred)

Defining the `on_tick`/`handle_event`/`build_view` interface as a `.wit` file
and generating bindings with `wit-bindgen`, instead of the `postcard` bytes of
[Domain 3](#domain-3-the-app-contract-abi), was considered and set aside for v1.
The guest is a component since the move to `wasm32-wasip2` ([D2.1](#d21)), but
its WIT world only carries the `postcard` bytes ([D3.9](#d39)): what stays
deferred is the per-call, typed interface.

##### Reasoning

The upside is real: richer types (strings, records, variants, lists) would cross
the boundary natively instead of through a manually-sized buffer, and a
component-model guest isn't necessarily Rust-only — any language with a
component target (C, TinyGo, componentize-py) could implement the same
interface. Also not a new dependency: `wit-parser` and `wasm-compose` are
already pulled in transitively by `wasmtime`, same as D9.1.

Set aside because it's a real rewrite of the abi crate, not an incremental
addition — the right call once cross-language guests or a stronger
interface-versioning story become actual requirements, not before.

### Domain 10: Forward compatibility

Three framework-wide goals that aren't solved here — and confirmation that
nothing decided in this record forecloses any of them.

#### D10.2

**Backend-agnosticism is a `termoxide_rendering` concern this record doesn't
touch, but doesn't block either** (deferred)

The app-facing boundary (Domain 3) never mentions a terminal backend: the guest
builds without `crossterm` ([D3.8](#d38)), and colours cross as the framework's
own `Color`. Its view still carries ratatui's `Style`, `Modifier` and `Rect`, as
stand-ins until the resolved style and a framework rect replace them
([D3.5](004-serialization.md#d35)). What else is coupled to ratatui is
`termoxide_rendering`'s `Renderer`, which predates this record.

##### Reasoning

This is a direct, if previously unstated, consequence of [D2.3](#d23) ("guest
computes data, host renders"): a guest that called a specific backend's API
directly would have hard-wired every app to it, unfixable without recompiling
every app built on this framework. Making the guest backend-blind is what leaves
the door open for host to swap backends later, behind a `RenderBackend`-shaped
trait `termoxide_rendering` would need to be generic over
(`ratatui`/`crossterm`/other, via Cargo feature) — separate, pre-existing work
this record neither does nor blocks.

## Prior art

- The project's own earliest drafts, process-supervisor and
  watchexec-supervisor, restarted the whole process on every change
  ([D2.1](#d21)).
- The [`hot-lib-reloader`](https://crates.io/crates/hot-lib-reloader) crate and
  hand-rolled `libloading`, the two native-dylib transports drafted and rejected
  ([D2.1](#d21), [D2.2](#d22)).
- Neovim plugins, tmux plugins, and `cargo`'s build scripts and proc-macros,
  which run arbitrary native code under the same trust model ([D1.2](#d12)).
- The styling ADR (TermOxide/TermOxide#177), whose drafting process this record
  followed: candidates drafted to an identical contract and live-tested,
  including real crashes, hangs, restarts and a concurrency stress test, before
  any comparison was trusted.

## Unresolved questions

Unverified, to check before relying on:

1. Why the hot-reload end-to-end tests fail under
   `cargo tarpaulin --follow-exec`: the run times out on the first build, then,
   given more time, segfaults — most likely `wasmtime`'s signal handlers under
   ptrace. CI runs them under `cargo llvm-cov` instead, which instruments the
   binaries rather than tracing them, so their coverage still counts.

## Future work

Out of v1, but foreclosed unless one specific thing already decided is followed
([Domain 10](#domain-10-forward-compatibility)):

| Capability                                        | Discipline required now                                                                                                                                             | Ref                              |
| ------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------- |
| Backend-agnosticism (ratatui / crossterm / other) | Guest never depends on a terminal backend; ratatui's `Style`/`Rect` in its view are stand-ins, to be replaced ([D3.5](004-serialization.md#d35))                    | [D2.3](#d23)                     |
| Typed WIT interface                               | Encoding is generic (`postcard` over any `Serialize` type), not hand-rolled per app, so there's nothing to unwind at every call site if the wire format is replaced | [D3.2](004-serialization.md#d32) |

Also deferred: validating a rebuilt module with `wasm-tools`/`wasmparser` before
loading it ([D9.1](#d91)), a typed WIT interface ([D9.2](#d92)), and wiring the
permissive WASI filesystem and network capabilities ([D7.1](#d71)).
