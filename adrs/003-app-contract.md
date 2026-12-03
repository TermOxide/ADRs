---
feature: app-contract
start-date: 2026-09-30
status: draft # draft | accepted | rejected | deferred | superseded by NNN
author: ciznia
related-issues:
  - https://github.com/TermOxide/ADRs/pull/2
  - https://github.com/TermOxide/TermOxide/pull/196 # the original HTML record
---

# App contract

## Summary

The contract every app has with the framework, whatever runs it. An app
implements termoxide's own `App` trait and is `Clone + 'static`; its value is
its state, held in `Signal` fields; it takes `Event`s and answers with a
`ViewNode` tree. No call in its frame loop takes more than a few milliseconds,
and no `App` method is called from inside another, by the framework or by the
app.

Its text comes from the spec in TermOxide/TermOxide#196, kept to what holds
wherever an app runs.

## Motivation

An app should be written once and run unchanged wherever the framework runs it.
That holds only if what an app is, its trait, its state and its view, is defined
apart from any way of running it.

## Detailed design

What every app must satisfy, whatever runs it. The § numbers are the sections of
the original spec, shared across ADRs 003 to 010.

### 1. Invariants

These hold everywhere. A change that violates one is a design change, not a bug
fix.

1. **The app author's surface is the framework's own `App` trait.**
2. **No frame-loop call (`on_tick`/`handle_event`/`build_view`) may legitimately
   take more than a few milliseconds.** Any overrun is a bug by contract, not a
   case to diagnose further.
3. **No `App` method is called from inside another.** The framework calls each
   of them on its own, never from within another `App` method, and an app's
   implementation of one never calls another.

### 2. Core types

```rust
/// The entire app-author surface: termoxide's own trait.
pub trait App {
    fn track_view(&self);
    fn on_tick(&self);
    fn handle_event(&self, event: Event) -> bool;   // returns quit
    fn build_view(&self, viewport: Rect) -> ViewNode;
    fn mouse_capture(&self) -> bool { true }
}
```

- The app value is the state: its fields are `Signal`s.
- The app type is `Clone` and `'static`: termoxide's own run loop,
  `run_with_app`, keeps a clone of the app in its render effect.
- `Event` is `termoxide_event`'s; `ViewNode` is `termoxide_rendering`'s, with no
  `Raw` content.

## Examples and Interactions

A counter keeps its count in a `Signal` field of its `Counter` value.
`handle_event` updates it and returns whether to quit, and `build_view` turns it
into a `ViewNode` for the area it is given. Nothing in it says how it is run.

It interacts with the rest of the framework through:

- **Reactivity**: the app's state is its `termoxide_reactive` `Signal` fields
  (§2).
- **Rendering**: `build_view` returns `termoxide_rendering`'s `ViewNode` (§2).
- **Events**: `handle_event` takes `termoxide_event`'s `Event` and returns
  whether to quit (§2).

## Drawbacks

- The frame-loop budget is the app's obligation: an app whose call legitimately
  needs longer has to move that work out of the frame loop (§1).

## Alternatives

Does not apply: the `App` trait is the framework's own, and predates these ADRs.

## Prior art

Does not apply.

## Unresolved questions

Does not apply.

## Future work

Does not apply.
