---
feature: serialization
start-date: 2026-09-30
status: draft # draft | accepted | rejected | deferred | superseded by NNN
author: ciznia
related-issues:
  - https://github.com/TermOxide/ADRs/pull/2
  - https://github.com/TermOxide/TermOxide/pull/196 # the original HTML record
  - https://github.com/TermOxide/TermOxide/pull/210
  - https://github.com/TermOxide/TermOxide/pull/215
---

# Serialization

## Summary

How the app's state and view become bytes, and how those bytes are recognised.
The app value is `postcard`-encoded, its signals by value ([D3.2](#d32)), behind
a fingerprint traced from its type, so state written by another shape of the
type is never silently decoded and never silently reset ([D3.7](#d37)). Views
are encoded the same way, as `ViewNode` trees with colours in the framework's
own `Color` ([D3.5](#d35)).

It encodes the app of [003](003-app-contract.md).

ADRs [004](004-serialization.md) to [010](010-cli.md) come from one record of 57
decisions, `D1.1` to `D10.3`, first recorded on 2026-09-30 as the hot-reload
record: HTML pages and a separate spec in the framework repository
(TermOxide/TermOxide#196). They were converted to the format of
[ADR 001](001-adr-process.md) and split by what each part applies to. Each
decision keeps its ID.

## Motivation

State has to cross boundaries the app's type doesn't: to a new generation of
the app in dev, and to disk between runs. Both need bytes the app can read back,
and a way to tell when those bytes were written by a different shape of the
state, since `postcard` decodes a reordered field or variant successfully as the
wrong one (§2.3).

## Detailed design

What the implementation must do. When something here looks arbitrary, the
decision behind it in [Alternatives](#alternatives) says why. The § numbers are
the sections of the original spec, shared across ADRs 003 to 010.

### 2. Core types

- The app type derives `Serialize` and `Deserialize`.
- A signal crosses as its value and comes back as a new signal holding it
  (`termoxide_reactive`'s `serde` feature); subscriptions don't cross.
- `Event` and `ViewNode` cross through their crates' `serde` feature.
- In a `ViewNode`, colours cross as `termoxide_layout`'s `Color`. The style and
  area are ratatui's `Style` (with `Modifier`) and `Rect`, stand-ins until the
  resolved style (with `FontStyle` for modifiers) and a framework rect replace
  them; each swap is a wire-schema change (§2.3). Underline colours don't cross.

#### 2.2 State encoding

State crosses the boundary via `postcard`, as the encoded app value
(`A: App + Serialize + DeserializeOwned`), inside the guest-side macro expansion
only. The outer host (§3) holds the resulting bytes as an opaque `Vec<u8>` and
passes them back in unexamined — host code must never contain a type parameter
for app state. Every call that changes state returns the new bytes to the outer
host, and only those: the guest compares the encoded app with the last bytes it
sent, so any signal counts, not only those the view reads. The host keeps the
latest state, and only that one, so a respawned subprocess (§4.3) resumes from
it. Earlier generations, to step back from a state that keeps crashing the
child, are left out until there is data on how often that happens; a persistent
run sets such a state's trace aside instead (§7).

#### 2.3 Wire-schema and state compatibility

Two separate fingerprints, checked at two separate points. Neither is covered by
§2.1.

A fingerprint is traced from the types, never bumped by hand. A deserializer of
our own builds a value of the type again and again, each pass taking every enum
it meets one variant further, until every variant of every enum has been
through. What it wrote down, each struct's fields and each enum's variants in
order, is hashed with 64-bit FNV-1a (not `std`'s hasher, whose algorithm may
change between Rust releases). `serde-reflection` was dropped for this: it only
completes the enum it is asked for, so an enum nested in the state kept its
first variant alone. A type the tracer can't build a value of, one that
validates what it decodes, has no fingerprint: a warning is logged and its check
is skipped.

- **Wire schema** — the fingerprint of the protocol's `Request` and `Response`
  (§3), which contain every framework type that crosses: the event types,
  `ViewNode`, `Color`, the style. The guest exports it as `wire-schema`; the
  subprocess checks it against its own on every generation, before the first
  request. Mismatch → reject the generation exactly like a failed rebuild
  (§4.3). `postcard` is positional and not self-describing (structs have no
  field names, enum variants are encoded by discriminant), so a reordered or
  inserted variant decodes *successfully* as the wrong one — it will not fail on
  its own.
- **State schema** — the state bytes are the app type's fingerprint (8 bytes,
  little-endian), then the `postcard`-encoded app. A generation given state with
  another fingerprint, or too short to hold one, does **not** decode it: it
  starts from the app as built and says so (`Started { reset: true }`), and the
  subprocess logs a warning. State with the right fingerprint that still fails
  to decode is an error, not a reset: the generation is rejected. Migration
  between state shapes is out of v1.
- Persistence (§7) has the same problem across a host *restart*: every entry of
  the state trace holds the state bytes, fingerprint included, so a trace from
  an older build is caught the same way.

The drafts' generated decode did
`postcard::from_bytes(bytes).unwrap_or_default()`, which loses state silently on
a decode error and does nothing about a decode that succeeds wrongly.

## Examples and Interactions

An app author adds a field to the state type and saves. The new generation's
fingerprint differs from the state's, so it doesn't decode the old bytes: it
starts from the app as built, reports `Started { reset: true }`, and the
subprocess logs a warning (§2.3). A trace written before the change is caught
the same way on the next run.

## Drawbacks

- A change to the state type's shape starts the app afresh at the next reload or
  run: migration between state shapes is out of v1 (§2.3).
- A type the fingerprint tracer can't build a value of has no fingerprint: its
  check is skipped, with a warning (§2.3).
- A signal comes back as a new signal holding its value, so nothing kept on the
  signal itself, such as its subscriptions, survives (§2).

## Alternatives

Each decision below states what was decided, the alternatives considered, the
reasoning, and the consequences. Its status is one of: **accepted**, decided and
in scope for v1; **deferred**, out of v1, structurally preserved; **reserved**,
shape fixed, capability unbuilt; **unverified**, rests on an unchecked claim.
Superseding a decision means adding a new one rather than editing the old; the
rejected alternatives are the record's main value.

### Domain 3: The app contract (ABI)

#### D3.2

**State crosses the boundary as `postcard`-encoded bytes: the app value, its
signals by value** (accepted)

The app's state is its `App` value. Its fields are signals, which serialize as
their current values and deserialize as new signals holding them
(`termoxide_reactive`'s `serde` feature), so the app type needs exactly one
thing beyond being a plain struct: `#[derive(Serialize, Deserialize)]`. The
macro's generated exports handle encode/decode internally — no hand-rolled wire
format, no fixed-size `#[repr(C)]` struct kept in sync by hand.

##### Alternatives considered

- **Hand-defined `#[repr(C)]` structs** (what the original dylib-view-swap draft
  did) — both sides must keep every field in sync by hand, on pain of undefined
  behavior if they ever drift.

##### Reasoning

The app author should not have to hand-maintain a byte-for-byte struct layout,
so the framework generates the encoding instead. `postcard` handles arbitrary
`Serialize` types generically; the macro calls it the same way for every app.
This trades a hand-kept layout for a generated one — it does not make schema
drift disappear, which is why [D3.4](007-dev-runtime.md#d34) and [D3.7](#d37)
exist.

#### D3.5

**Views cross as `ViewNode` trees, with colours in the framework's own `Color`**
(accepted)

The tree `build_view` returns crosses as `postcard` bytes, through the `serde`
features of `termoxide_rendering` and `termoxide_event`. Colours cross as
`termoxide_layout`'s `Color`: named, RGB or indexed. A node's style and area are
still ratatui's `Style` (with its `Modifier`) and `Rect`, as stand-ins: the
resolved style replaces `Style` once it exists, with `FontStyle` taking over
from `Modifier`, and a framework rect replaces `Rect`. Each swap is a
wire-format change, caught by [D3.4](007-dev-runtime.md#d34). `ViewContent::Raw`
is removed.

##### Alternatives considered

- **ratatui's own `serde` for its colours** — rejected. Its `Color` serializes
  as text and deserializes through an untagged enum, which needs a
  self-describing format: `postcard` can't decode it, and Rust's orphan rule
  forbids replacing another crate's implementation.
- **A wire-only copy of ratatui's colour, style and cell types** — rejected: a
  duplicate kept in sync by hand, when the framework already has a `Color`.
- **A self-describing format** (CBOR, MessagePack), so ratatui's `serde` works —
  not chosen: larger, slower frames and colours as text, against [D3.2](#d32).
- **Keep `Raw` nodes**, drawn in the guest and sent as their cells — rejected: a
  closure can't cross, and drawing ratatui widgets ties apps to ratatui rather
  than to the framework's view.

##### Reasoning

This entry used to be a placeholder: a five-value `Color` and styled `Line`s, to
be enriched once the backend work settled. With the framework's own view
crossing ([D3.1](007-dev-runtime.md#d31)), the vocabulary is the framework's.
ratatui's `Style` stays only because the resolved style it stands in for is not
built yet.

##### Consequences

Underline colours don't cross: ratatui only has them with its `underline-color`
feature, which needs `crossterm`, so a wasm guest has no such field. `FontStyle`
has no `REVERSED`, `HIDDEN` or `RAPID_BLINK`; the resolved style has to settle
those before it replaces `Modifier`.

#### D3.7

**App state carries a schema fingerprint; a mismatch is never silently decoded
and never silently reset** (accepted)

Host holds the app's state as opaque bytes ([D3.3](007-dev-runtime.md#d33)) and
hands them to whichever generation is loaded. If the app author edits the
*shape* of their state type — adds, removes, reorders or retypes a field — those
bytes no longer mean what the new generation expects. The blob therefore starts
with a state-schema fingerprint produced by the guest, traced from the app's
type like [D3.4](007-dev-runtime.md#d34)'s. On a mismatch the new generation
does not decode it: it starts from the app as built, says so in its reply, and a
notice is written to the log
([Domain 6](005-logging.md#domain-6-log-separation)). Migration between shapes
is out of v1.

##### Alternatives considered

- **Decode and hope** — worst outcome. `postcard` is positional and not
  self-describing, so changed bytes can decode *successfully* into wrong values,
  silently corrupting state rather than failing.
- **Fall back to `Default` on a decode error** — what the drafts' generated
  decode does today (`postcard::from_bytes(bytes).unwrap_or_default()`). It
  loses state with no signal when decoding fails, and does nothing about the
  case where decoding succeeds wrongly.
- **Reject the generation and keep the previous one**
  ([D5.4](008-fault-isolation.md#d54)) — safe, but it makes editing the state
  type impossible without restarting the host, which is the very edit that most
  often needs a reload.
- **Author-supplied migration functions** — the right long-term answer for
  keeping state across a shape change; deferred, not designed here.

##### Reasoning

The promise in [D1.1](007-dev-runtime.md#d11) — the running app survives an edit
with its state — holds only while the state type's shape is unchanged. The
honest alternative to pretending otherwise is to make the loss visible and
bounded: reset deliberately, say so, and never feed a generation bytes it will
misread.

##### Consequences

The decode tells "fingerprint mismatch" apart from "decode failure": state with
the right fingerprint that still fails to decode is an error, which rejects the
generation, not a reset. Persistence
([Domain 8](006-persistence.md#domain-8-state-persistence)) has the same problem
across a host *restart*; every entry of its state trace holds the fingerprint,
so a trace written by an older build is caught the same way.

### Domain 10: Forward compatibility

#### D10.1

**Partial/diff-based redraw is a wire-format change, not an architectural one**
(deferred)

`build_view` re-serializes the entire frame on every call today. Diffing — the
guest tracking its own previously-rendered frame and returning only changed
lines — would be an ordinary evolution of the wire format (same category as any
other change in [Domain 3](007-dev-runtime.md#domain-3-the-app-contract-abi)),
not something the transport, subprocess, or hang-protection layers need to know
about.

##### Reasoning

An earlier draft of this reasoning leaned on `ratatui`'s own internal buffer
diffing as evidence the problem was "already solved" — confirmed live, that
diffing genuinely happens today, cursor-repositioning and single-character
writes rather than full-screen redraws. But that's a property of one specific
rendering backend, not of this architecture, and stops being true the moment the
backend isn't guaranteed to be `ratatui` ([D10.2](007-dev-runtime.md#d102)). If
diffing is ever built to survive backend choice, it has to live in
`termoxide_rendering` itself, computing the diff between successive `ViewNode`
trees backend-independently — not delegated to whatever the active backend
happens to do internally.

A trap during a diff-computing `build_view` is exactly as atomic and recoverable
as one during a full-frame call ([D2.3](007-dev-runtime.md#d23)) — host either
gets a complete update or an error, never a half-applied frame, regardless of
whether that update is a diff or a full frame.

##### Consequences

If built: recommended default is guest-side "last frame" state, reset to
full-redraw immediately after every reload rather than threaded through
[persistence](006-persistence.md#domain-8-state-persistence) — a reload is rare
and human-paced, so one full-frame redraw right after a swap is free in
practice.

## Prior art

- The drafts' generated decode,
  `postcard::from_bytes(bytes).unwrap_or_default()`, which lost state silently
  on a decode error and did nothing about a decode that succeeded wrongly
  (§2.3).

## Unresolved questions

None.

## Future work

Out of v1, but foreclosed unless one specific thing already decided is followed
([Domain 10](007-dev-runtime.md#domain-10-forward-compatibility)):

| Capability                | Discipline required now                                                                                                           | Ref          |
| ------------------------- | --------------------------------------------------------------------------------------------------------------------------------- | ------------ |
| Partial/diff-based redraw | State crosses as generic, app-opaque bytes, never a fixed per-field layout that would make a later diff format a breaking rewrite | [D3.2](#d32) |

Migration between state shapes is out of v1 (§2.3).
