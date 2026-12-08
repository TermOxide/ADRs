---
feature: component-events
start-date: 2026-12-07
status: draft # draft | accepted | rejected | deferred | superseded by NNN
author: Vanou
related-issues: https://github.com/TermOxide/ADRs/pull/4
---

# Events as node attributes

## Summary

Input events are handled by the node they happen on, through typed `on_*`
attributes (`on_click`, `on_key_press`, `on_scroll`...) set from the builders
and from RSX, instead of one `App::handle_event` that sees every event. The
`App` trait loses `handle_event`, `on_tick` and `track_view`: time comes from
opt-in timers, resizes from an event, and the view is built inside the render
effect so its signal reads are tracked by construction. The `on_*` set lives on
the primitives (`container`, `text`, `raw`), like DOM attributes on an
`HTMLElement`; components forward it to their root and only add semantic events
of their own. There is no event bus and no message enum.

## Motivation

Today an app receives every event in one `handle_event(&self, event) -> bool`
and has to work out for itself which part of the screen an event was meant
for. `termoxide_event` already reports mouse positions in terminal cells, and
`EventRouter` already builds a hit map, but nothing consults it: mouse events
route to `None`, focus is never assigned, and `ButtonBuilder` drops its `msg`
because nothing delivers it. Meanwhile `Button` carries its own `on_click` field
next to `CommonFields::event_handler`, and setting the first silently discards
the second.

Three more things in the run loop hang off the same design:

- `App::on_tick` exists to advance time-based state, and the tick branch of the
  loop is also the only place a terminal resize is noticed, because
  `termoxide_event` drops `crossterm`'s resize event.
- `App::track_view` repeats, by hand, the list of signals `build_view` reads.
  `external_app_mouse` reads four signals in `track_view` and reads the same
  four again with `get_untracked` in `build_view`; forgetting one in the first
  leaves the UI stale with no error.
- `ChannelReady`, a stream handshake with no input, reaches every app's
  `handle_event` and has to be matched.

The expected outcome is that an app author attaches behaviour where it
belongs, as in

```rust
<Button
    label="  RUN  "
    area={button_area}
    on_click={move || progress.update(|v| *v = v.saturating_add(2).min(100))}
/>
```

and writes no event loop glue.

## Detailed design

### Remove the global entry points

- `App::handle_event`, `App::on_tick` and `App::track_view` are removed. `App`
  keeps `build_view` and `mouse_capture`.
- `EventRouter`'s `KeySignalBindings` (`bind_key_set`, `bind_key_update`) are
  removed: a table of key-to-signal actions is `handle_event` in another form,
  and `on_key_press` on the root covers it.
- `Msg` and the `msg` prop of `Button` are removed. Nothing delivers them, and
  they duplicate what callbacks do.
- Stopping the app is a call, `termoxide::quit()`, instead of returning `true`.
  The loop stops after the dispatch in progress, and events queued behind it
  are dropped, as today.
- `Event::ChannelReady` stays in `termoxide_event`, where it is useful to a
  consumer of a bare `EventStream`, but the run loop consumes it: no handler
  ever sees it.

### Two layers: primitives and components

- The primitives are a closed set: `container`, `text` and `raw`. They own
  layout (`area`), style, `id` and `key`, and the whole `on_*` set below. The
  set lives in `CommonFields`, so every `NodeBuilder` gets the setters for free.
- A component composes primitives. Its builder forwards every `on_*` to its
  root primitive and adds semantic events only where it has some (`on_change`,
  `on_submit` for a future `Input`). A component never re-implements a raw
  event: `ButtonBuilder` drops its own `on_click` field and uses the common
  one, which removes the overwrite described in Motivation.
- `ProgressBar` and `Button` are components. That `ProgressBar` is a single
  `raw` leaf is an implementation detail.

### The `on_*` set

Raw events, available on every primitive:

- `on_key_press`: a key press (the stream reports presses only, so there is no
  `on_key_release`).
- `on_mouse_down`, `on_mouse_up`: a button action, with its cell.
- `on_click`: a `Down` and an `Up` on the same node. `Up` and `Drag` do not
  always say which button was used (`MouseEventKind`), so the click is matched
  on the node and carries the button of the `Down`.
- `on_mouse_drag`: the pointer moved with a button held.
- `on_mouse_move`: the pointer moved with no button held.
- `on_mouse_enter`, `on_mouse_leave`: derived by the router from consecutive
  moves, which therefore keeps the last hovered node.
- `on_scroll`: any of the four wheel directions, which the payload tells apart.

Reserved, not specified here: `on_focus` and `on_blur`, which come with focus
management (Future work).

Each handler receives an `EventCtx<E>`, where `E` is the matching payload
(`KeyEvent`, `MouseEvent`...): `ctx.event()` returns it,
`ctx.stop_propagation()` stops the bubbling, `ctx.target()` returns the id of
the node the event started on. A handler that needs none of it takes no
argument: the setters accept both `Fn()` and `Fn(&EventCtx<E>)` through a
marker-typed `IntoHandler` trait. The closure bounds stay
`Send + Sync + 'static`, and a handler is written as a `move` closure over the
`Copy` signal handles it touches, as `on_click` is today.

### Dispatch

- A **mouse** event targets the topmost node whose `area` contains the cell
  (last drawn wins, as `HitEntry` already documents). A **key** event targets
  the focused node, or the root while no node is focused, which is always the
  case until focus lands.
- The event then bubbles from the target up to the root, calling the matching
  handler on each node, until a handler calls `stop_propagation`. There is no
  capture phase.
- The path is found by walking down from the root through the `area`s. There
  are no parent pointers in `ViewNode`.
- The hit map is built from the tree that was last painted (see below), so an
  event always hits what is on screen. `on_mouse_move`, `on_mouse_enter` and
  `on_mouse_leave` cost a hit test on every `Moved`: it is only done while at
  least one node in the tree has such a handler.

### Storage on `ViewNode`

`ViewNode` is `Clone` and, with the `serde` feature, `Serialize` for hot
reload. Handlers are `Arc`ed closures held in an optional field that is skipped
by `Serialize` and `Debug`, so cloning a node shares them and the hot-reload
wire schema is unchanged.

### No tick: resize and timers

- `termoxide_event` adds `Event::Resize(columns, rows)` and `translate` keeps
  `crossterm`'s resize instead of dropping it. The loop reacts by updating the
  viewport and repainting; the viewport poll in the tick branch goes away.
- The tick interval is removed from the loop. Time-based state uses
  `termoxide::use_interval(duration, f)`, called from setup code. It spawns a
  task owned by the active `Owner`, disposed with it, whose closure writes
  signals like any other writer. The 8 ms input poll stays as it is.

### The view is built inside the render effect

- `build_view` runs inside the loop's `RenderEffect`. Every signal it reads is
  tracked, `track_view` is not needed, and the effect keeps the latest tree and
  requests a repaint. The frame pacer paints the latest tree, so several writes
  in one iteration cost one rebuild: effect re-runs are scheduled on the
  executor and the loop already yields before deciding to draw.
- The viewport is a `Signal<Rect>` that the loop writes on resize. The effect
  reads it, so `build_view(viewport)` is rebuilt on a resize without a special
  case.
- A panic in `build_view` is still caught by the guard and reported as a loop
  failure.

### Effects

- `termoxide_components::use_effect` is removed from the public API. A view
  function runs again on every change, so an effect created while building a
  view would be created again each time, with no stable identity to dedupe it
  as React's hook order gives it.
- `Effect` (re-exported from `termoxide_reactive`) stays, for setup code that
  runs once and syncs with the outside world: logging, I/O. Derived values use
  `Memo`.

### Public API and breakage

This breaks every existing app: `App` loses three methods, `Event` gains a
variant (apps matching it exhaustively need an arm), `Button` loses `msg`, and
`on_click` on a `Button` fires on a click rather than on the press. The demos
and e2e fixtures are migrated with the implementation. Crates touched:
`termoxide` (trait, loop, `quit`, `use_interval`), `termoxide_rendering`
(`CommonFields`, `ViewNode`, `EventRouter`), `termoxide_components` (`Button`,
`ProgressBar`, `use_effect`), `termoxide_event` (`Event::Resize`).

## Examples and Interactions

An app that quits on `q` and counts ticks, written with this design:

```rust
struct AppState {
    count: Signal<u32>,
    ticks: Signal<u64>,
}

impl AppState {
    fn new() -> Self {
        let state = Self { count: Signal::new(0), ticks: Signal::new(0) };
        let ticks = state.ticks;
        use_interval(Duration::from_millis(100), move || {
            ticks.update(|t| *t += 1);
        });
        state
    }
}

impl App for AppState {
    fn build_view(&self, viewport: Rect) -> ViewNode {
        let count = self.count;
        el(Container)
            .area(viewport)
            .on_key_press(move |ctx| {
                count.update(|c| *c += 1);
                if ctx.event().code == KeyCode::Char('q') {
                    quit();
                }
            })
            .children([text(format!("ticks: {}", self.ticks.get()))])
            .build()
    }
}
```

There is no `track_view`: `self.ticks.get()` subscribes the render effect by
itself. A click on a nested text node reaches a handler on its container
through bubbling, unless an inner handler stops it:

```rust
el(Container)
    .on_click(move || log.update(|l| l.push("panel")))
    .children([
        text("inner").on_click(move |ctx| {
            ctx.stop_propagation();
            log.update(|l| l.push("inner"));
        }),
    ])
```

- **Reactivity.** Handlers write signals; the effect rebuilds the view; the
  pacer paints. A handler runs synchronously during dispatch, and the effect
  re-runs on the executor after it, so a handler never observes a half-rebuilt
  view.
- **Rendering and layout.** The hit map comes from the painted tree and uses
  the `area` each node got from layout, so no conversion is needed between the
  coordinates of a `MouseEvent` and those of a node.
- **Events crate.** `termoxide_event` stays backend-agnostic: `Resize` is added
  to its `Event`, translated in `backend.rs` like the other kinds.
- **Hot reload.** The tree is rebuilt after a reload, so handlers are the new
  code's; none cross the wire.

## Drawbacks

- Every write rebuilds the whole view, where the pacer today builds it once
  per frame that is actually drawn. Writes in one iteration coalesce, but a
  view that is expensive to build pays for rebuilds the screen does not show.
- It is a breaking change for every app, and `Event` grows a variant.
- The dispatch machinery (hit test, path, bubbling, hover state) is new code in
  `EventRouter` that has to be correct before any mouse handler works.
- Global hotkeys need a handler on the root, and keep doing so until focus
  exists, so two unrelated parts of an app cannot both own a key by focus.
- Animation and polling become opt-in code in setup rather than a free
  `on_tick`.
- `on_click` firing on a click rather than on the press changes how a `Button`
  feels for apps that relied on the press.

## Alternatives

### Keep `handle_event` (rejected)

A single `fn handle_event(&self, event) -> bool` is what a `ratatui` app does
and costs the framework nothing. But it cannot tell which node an event was
for, so every app re-implements hit testing against areas it computed itself,
and the hit map in `EventRouter` stays unused. It also keeps the stream
handshake in app code.

### An event bus or channel (rejected)

Components would publish events and the app would subscribe. That adds an
indirection with its own ordering and lifetime rules, erases the target of an
event unless it is carried in the payload, and leaves nothing to tell where an
event bubbles. A callback attached to the node is local and visible in the
view.

### Message enums, as `Msg` (rejected)

An Elm-style `Msg` carried by a component and delivered to an `update`
function. It needs a central `update` match, which is `handle_event` again, and
the one existing use (`Button::msg`) is already dropped by the builder.

### `on_*` only on components (rejected)

A `text` node could not be clicked, every component would redeclare the same
setters, and a component that composes several primitives would have to choose
which one gets the handler. Attributes on the primitives, forwarded by the
component, keep one implementation of each event.

### `on_*` only on interactive primitives (rejected)

It saves a field on `text`, but forces a wrapper `container` around any text
that must react, and every node has an `area` anyway, so hit testing does not
need the distinction.

### Keep `on_tick` (rejected)

It ties every timer to one 100 ms cadence, wakes the loop with nothing to do,
and is only needed because resizes are not reported. With `Event::Resize` the
tick has no reason left to be in the trait; `use_interval` gives each timer its
own period and its own owner.

### Keep `track_view` (rejected)

It is a second copy of the dependency list of `build_view`, maintained by hand,
with no error when the two drift apart.

### Allow `use_effect` in views (rejected)

The view function re-runs on each change, so each run would register another
effect on the app owner, with nothing to dedupe or dispose the earlier ones.
Persistent per-component state needs an instance identity, which is a separate
decision (Future work).

### A capture phase (rejected)

Bubbling covers parent-level handling; a capture phase doubles the dispatch
paths for a case no TermOxide component has asked for yet.

## Prior art

- **React** puts the same event attributes on every DOM element
  (`DOMAttributes<T>` for `HTMLElement`), passes a synthetic event with
  `stopPropagation`, and bubbles. This design takes that split between a
  closed set of primitives that own the attributes and components that forward
  them. React's hooks give effects a stable identity through call order; a
  view function re-run on each change here has no such thing, which is why
  `use_effect` is dropped.
- **SolidJS** and **Leptos** attach handlers to nodes (`onClick`, `on:click`)
  and build the view once, with fine-grained updates. TermOxide rebuilds the
  whole view from the effect instead, so the cost model differs, but the
  handler-on-the-node shape is the same. Leptos also ships interval helpers
  owned by the reactive scope, as `use_interval` is here.
- **Dioxus** passes an event object to handlers, with `stop_propagation`,
  and bubbles.
- **Ratatui** has no widget events: the application owns the loop and matches
  `crossterm` events, which is the `handle_event` model this ADR removes.
- **Textual** routes mouse and key events to widgets, bubbles messages up the
  tree, and offers `set_interval` for timers rather than a global tick.
- **Bubble Tea** has one `Update(msg)` function and `tea.Tick` commands: the
  Elm model rejected in Alternatives. It suits a design with one state value;
  here state is split across signals.
- **Ink** exposes a global `useInput` hook plus a focus system: close to a
  root-level `on_key_press` with focus, which is where this design heads.

## Unresolved questions

- The brief this ADR came from lists a collision between signals that need a
  tick and a synchronous pool, as the problem with events. Its cause is not
  established here, and nothing above relies on it. It should be reproduced, or
  dropped, before acceptance.
- Is `on_key_press` the right name, or `on_key_down` for familiarity? The
  stream only has presses, so `down` would imply a `key_up` that does not
  exist.
- Should `termoxide::quit()` reach the loop through a context handle, or a
  global in the active `Owner`? A global is simpler to call; a handle is
  testable.
- Is `Fn()` plus `Fn(&EventCtx<E>)` through a marker trait worth its type
  complexity, against only `Fn(&EventCtx<E>)`? It keeps the `on_click={move ||
  ...}` form but makes the setters' signatures harder to read.
- Where does `use_interval` live, given that `termoxide_reactive` has no timer
  and no dependency on a runtime?

## Future work

- Focus: assigning it, Tab and Shift-Tab traversal, `on_focus` and `on_blur`,
  and sending key events to the focused node.
- Stateful components: persistent per-instance state keyed by `key`, which
  would also give effects a stable identity.
- Replacing the 8 ms input poll with a wakeup from the reader thread.
- Semantic events for form components (`on_change`, `on_submit`) when an
  `Input` exists.
- A paste event, now that `translate` drops it.
- Implementation issues, linked here once they exist.
