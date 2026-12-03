---
feature: styling
start-date: 2026-08-18
status: draft # draft | accepted | rejected | deferred | superseded by NNN
author: renman-ymd
related-issues: https://github.com/TermOxide/TermOxide/pull/177
---

# The styling system

## Summary

A signal-driven, JSX-like TUI framework in Rust. Forty-eight decisions about how
style is written, resolved, inherited, animated and finally turned into bytes —
with what was rejected and why.

## Motivation

The three questions this record answers:

| Question | Answer |
|---|---|
| Which syntax — CSS, SCSS, React Native, StyleX? | **None of them.** A typed `Style` value with a `style!` literal macro. StyleX's merge semantics are adopted; its compiler is not. [Domain 2][d2.1] |
| Where does the styling layer live? | **Nowhere separate.** No compilation stage and no stylesheet artifact — an effect writes a value into a live node. [Domain 10][d10.1] |
| Adopt the CSS spec, or write a TUI styling standard library? | **Neither wholesale.** Flexbox semantics via Taffy; four units; deliberate divergence on box model, borders and overflow. [Domain 5][d5.1] |

## Detailed design

Recorded 18 August 2026. Superseding a decision means adding a new entry rather
than editing an old one; the rejected alternatives are the record's main value
and should survive.

Each decision has one of these statuses:

- **Accepted:** decided and in scope for v1
- **Deferred:** out of v1, structurally preserved
- **Reserved:** shape fixed, capability unbuilt
- **Unverified:** rests on an unchecked claim

**Project:** signal-driven, JSX-like TUI framework in Rust  
**Status:** design complete, unimplemented

Read §1 and §2 before writing any code. Everything else can be read on demand.

### 1. Invariants

These hold everywhere. A change that violates one is a design change, not a bug
fix.

1. **Style is a value, not a language.** No CSS/SCSS parser, no selectors, no
   specificity, no cascade, no string-addressable property namespace in the
   public API.
2. **A style change never re-runs a component function.** It re-runs one closure
   and writes into one node.
3. **One width authority.** Every width query in the process — layout, paint,
   truncation, wrapping, cursor placement, mouse hit-testing — goes through the
   injected oracle. A direct call to `unicode_width::UnicodeWidthStr::width`
   anywhere is a defect.
4. **Colours stay symbolic until paint.** No `Style` ever holds a resolved
   escape sequence.
5. **Children tile their parent exactly.** No gaps, no overflow from rounding.
6. **Clip at paint, never clamp at layout.** Children are laid out at natural
   size.
7. **Layout and paint read `presented_style`, never `target_style`.**

### 2. Core types

```rust
/// Partial by construction. Every field is tri-state.
pub struct Style { /* ~40 fields, all Property<T> */ }

pub enum Property<T> { Unset, Inherit, Value(T) }

pub enum Unit { Cells(i16), Percent(f32), Fr(f32), Auto }

pub enum Color {
    Rgb(u8, u8, u8),
    Base16(u8),      // 0..=15, the user's terminal palette
    Semantic(Sem),   // Accent, Error, Warning, Surface, Muted, …
}

pub enum Layer { Base, Overlay }        // v1. Sort key is (Layer, i32).

pub struct TerminalProfile {
    pub generation: u32,
    pub color_tier: ColorTier,          // TrueColor | Ansi256 | Ansi16 | Mono
    pub palette: Option<NamedPalette>,  // e.g. a Catppuccin flavour
    pub width: Arc<dyn WidthOracle>,
    pub mouse: bool,
    pub osc66: bool,
    pub mode2027: bool,
}
```

#### 2.1 Property classification

Every property carries a compile-time class. This drives dirty-bit selection and
animatability.

| Class | Meaning | Examples |
|---|---|---|
| `Paint` | Cannot move a rectangle | `fg`, `bg`, `bold`, `underline`, `border_style`, `text_overflow` |
| `Layout` | Can move a rectangle | `width`, `min_width`, `flex_grow`, `display`, `text_wrap` |
| `Both` | Moves the box and changes what fills it | `padding`, `border_sides` |

Store the class in a `const` table keyed by property index. Do not derive it at
runtime.

#### 2.2 Property table

Paint: `fg`, `bg`, `bold`, `dim`, `italic`, `underline`, `strikethrough`,
`reverse`, `border_style` (`Single | Double | Rounded | Thick | Ascii | None`,
**per box, never per side**), `text_overflow` (`Clip | Ellipsis`).

Layout: `display`, `width`, `height`, `min_width`, `max_width`, `min_height`,
`max_height`, `flex_direction`, `flex_grow`, `flex_shrink`, `flex_basis`,
`align_items`, `align_self`, `justify_content`, `gap`, `position`, `inset_*`,
`text_wrap` (`None | Char | Word`).

Both: `padding_*`, `border_sides` (bitflags: which of the four sides are drawn).

Not present, deliberately: `box_sizing` (always border-box), `border_width`
(always one cell), `overflow: visible`, `z_index`, `calc()`, `clamp()`,
`px`/`em`/`rem`/`vh`/`ch`.

#### 2.3 Merge

```rust
impl Style {
    /// Last write wins per property. `other`'s set properties overwrite `self`'s.
    /// Unset in `other` leaves `self` untouched. No specificity. No !important.
    pub fn merge(self, other: Style) -> Style;
}
```

Precedence is argument order and nothing else. Component authors write merge
chains explicitly; the framework never orchestrates a merge.

#### 2.4 Authoring

<!-- rumdl-disable MD013 -->
```rust
const HEADER: Style = style! { bg: Surface, bold: true, pad_x: 2, min_width: 20 };

let dynamic = Style::new().bg(theme.accent()).padding(1);   // runtime, from config
```
<!-- rumdl-enable MD013 -->

`style!` must be `const`-evaluable when all values are literals. The builder
must be able to construct any `Style` the macro can, because applications build
styles from their own config files at runtime.

There are **no flattened shorthand props**. `<Box style={s}>` is the only form;
`<Box bg=Blue>` does not exist.

### 3. Node and tree

<!-- rumdl-disable MD013 -->
```rust
pub struct Node {
    pub own_style: Style,               // as authored/merged
    pub target_style: Style,            // after inherit resolution
    pub presented_style: Style,         // after animation; layout and paint read THIS
    pub inherited: Rc<Inherited>,       // shared by pointer with parent when not overriding
    pub paint_dirty: bool,
    pub layout_dirty: bool,
    pub subtree_paint_dirty: bool,
    pub layer: (Layer, i32),
    pub style_effect: Option<EffectHandle>,   // node owns it; drop node → drop effect
    // …children, parent, measured cache
}
```
<!-- rumdl-enable MD013 -->

- Nodes live in a **slotmap arena**. Effects hold `NodeId` + a scheduler handle,
  never `Rc<RefCell<Node>>`.
- **The node owns its style effect.** No effect may outlive the node it writes
  to.
- `presented_style` exists in v1 even though v1's interpolator is a copy. Do not
  collapse the two slots.

#### 3.1 Inheritance

Paint properties inherit; layout properties do not. `Property::Inherit` opts a
non-inheriting property in.

Implement by pointer sharing: a node that overrides no inherited property stores
its parent's `Rc<Inherited>` directly. A parent changing an inherited property
allocates one new `Inherited` and sets its own `subtree_paint_dirty`.
**Never walk the subtree to propagate inherited values.**

#### 3.2 Invalidation

| Trigger | Sets |
|---|---|
| `Paint` property changed | `paint_dirty` on that node |
| `Layout` or `Both` changed | `layout_dirty` on that node (and ancestors as the solver requires) |
| Inherited property changed | `subtree_paint_dirty` on that node — paint's descent honours it |
| `TerminalProfile.generation` changed | drop all cached measurements, relayout from root |

### 4. Pipeline

```text
COMPILE TIME   style!{…}                    → const Style
TREE BUILD     component fn                 → nodes in arena
PER CHANGE     ① merge  → target_style
               ② inherit → Rc<Inherited>
PER FRAME      ③ animate → presented_style
               ④ layout  presented[Layout|Both] → taffy → integer edges
               ⑤ paint   presented[Paint|Both] + profile → cells
               ⑥ diff    cell buffer → CUP + SGR bytes
```

There is **no separate style compilation stage** and no stylesheet artifact.

#### 4.1 Layout (stage ④)

- **Taffy, low-level API**, over the framework's own node tree. Do not let Taffy
  own the nodes.
- **Two passes.** Solve base layer → collect portal anchors → solve overlay
  layers against anchor rectangles → paint layers in `(Layer, i32)` order. v1
  ships centred modals (no anchor needed); the two-pass driver is built
  regardless.
- **Rounding.** Round absolute edges to integers, derive
  `size = right_edge − left_edge`. Siblings that "should" be equal may differ by
  one cell. Taffy's rounding is a separable pass (`RoundTree` / `round_layout`)
  — read its source before deciding whether to replace it.
- **Units are literal.** `padding: 1` is one cell each side, visually
  asymmetric. Provide `pad_x`/`pad_y`. The 2:1 convention belongs in
  widget-library defaults, not the solver.

#### 4.2 Leaf measurement

<!-- rumdl-disable MD013 -->
```rust
fn measure(&self, available: Size<AvailableSpace>, oracle: &dyn WidthOracle) -> MeasuredSize;

pub struct MeasuredSize { pub min_content: Size<u16>, pub max_content: Size<u16> }
```
<!-- rumdl-enable MD013 -->

Take `available` from day one even though v1 ignores it — wrapping makes height
depend on width, and retrofitting the signature touches every leaf and the whole
driver. Flexbox needs both content sizes to resolve `flex_grow`.

Cache measurements with the `TerminalProfile.generation` they were taken under.
Stale generation → remeasure.

#### 4.3 Paint (stage ⑤)

Colour lowering, in this order:

```text
Semantic/Base16 → resolve against palette → Rgb
                → interpolate in Oklab (if animating)
                → quantize to tier (TrueColor | 256 | 16 | Mono | NamedPalette)
                → SGR bytes
```

Quantize **last**. Quantizing before interpolation makes a fade step through
arbitrary palette entries.

Emit **absolute cursor positioning (`CUP`)** per run or per line. Never relative
movement derived from a computed width — this is what bounds the damage when a
width guess is wrong.

Record per-cell provenance (`table | probed | declared | clamped`) so suspect
cells can force full-line repaints and the grid can be re-derived when
capabilities change. This requires retaining source text per cell, not just
resolved glyphs.

### 5. Width oracle

Display width is an agreement with the other end of the pty, not a property of a
string. Implement a layered oracle, not a function:

1. **Default:** grapheme-cluster-aware table lookup (`grapheme-width`,
   `termwiz`, or a libghostty/librio wrapper). Segment with
   `unicode-segmentation`, measure per cluster.
2. **Calibrate:** CPR probing at startup over a small grapheme set. Print probe,
   `CSI 6 n`, diff the reported column. Only method that measures ground truth
   and the only one that sees through tmux. Cache the result.
3. **Upgrade:** DEC mode 2027 via `CSI ? 2027 $ p`. Treat a positive answer as
   an upgrade signal.
   **Never treat silence or a negative as a downgrade signal** — capable
   terminals often do not answer.
4. **Dictate:** OSC 66 (`\e]66;w=2;<text>\a`) behind a capability flag, off by
   default. Architecturally the correct fix; availability was Kitty and Foot
   only as of the research date.
5. **Clamp hostile input.** Zalgo, long virama chains, standalone regional
   indicators: clamp to 2 cells or substitute U+FFFD. Rendering something known
   to corrupt the grid is worse than a replacement character.

The oracle is a trait object injected at every consuming site. v1 freezes the
profile after startup probing; the generation counter exists so mid-session
reprobing is a data change later, not a refactor.

### 6. Interactive state

The framework maintains per-node flags and exposes them as signals: `hovered`,
`focused`, `active`, `disabled`. There is no pseudo-class engine.

```rust
let mut s = BASE.merge(theme.button()).merge(props.style);
if hovered() { s = s.merge(HOVER); }
if disabled() { s = s.merge(DISABLED); }
```

**Lint:** a component that defines a hover style with no focus equivalent warns.
Mouse reporting is unreliable under SSH and multiplexers, so hover-only
affordances disappear in those environments.

### 7. Component styling contract

Components expose **named style slots** as ordinary typed props:

```rust
#[component]
fn DataTable(
    style: Option<Style>,
    header_style: Option<Style>,
    row_style: Option<Style>,
    selected_row_style: Option<Style>,
) -> impl View
```

Plus a **theme context** provider for cross-cutting defaults. There is no
`::part()` escape hatch and no selector matching. Slot names are public API and
rustdoc is the discovery mechanism.

### 8. v1 scope

**In:** the `Style` type, `style!` + builder, merge, inheritance, node-level
reactive writes, dirty bits, Taffy integration with edge rounding, border-box,
one-cell borders, clip-at-paint, single overlay layer, centred modals, two-pass
driver, colour degradation with palette quantization, layered width oracle with
startup probing, `text_wrap: Char` plus approximate `Word`, paint-property
animation.

**Out of v1, structurally preserved:**

| Capability | What must be true now |
|---|---|
| Scrolling | Clip at paint; children laid out at natural size |
| UAX #14 line breaking | `text_wrap` already in `Style`, `Layout`-classified |
| Anchored dropdowns/tooltips | Two-pass layout driver exists |
| Layout animation | Animator before layout; two style slots per node |
| Mid-session reprobing | Generation counter on every cached measurement |
| Finer overlay ordering | Sort key is `(Layer, i32)` — never CSS z-index semantics |
| RTL / bidi | Cell writer indexed by position, not append order |

### 10. Glossary

**Cell** — one terminal grid position. Roughly 2:1 tall, font-dependent.
**Node** — one element in the tree; owns a rectangle. **Property** — one styling
attribute of a node. **Slot** — a named style prop exposing a component's
internal region. **Target style** — the resolved style a node should have.
**Presented style** — what is actually on screen this frame, possibly
mid-interpolation. **Oracle** — the injected width authority. **Tier** — a
colour capability level (truecolor, 256, 16, mono). **Generation** — a profile
version counter; invalidates cached measurements.

**Domain 1: Scope of the styling system.** What the framework owns, what it
deliberately hands back to the application developer, and the single decision
that deleted the largest source of permanent complexity.

### D1.1 — The framework provides a styling *type*, not a styling *language*

**Status:** accepted

There is no CSS/SCSS parser, no selector engine, no specificity rules, no
cascade, and no string-addressable property namespace in the framework's public
API. Styling is a Rust value.

#### Alternatives

- **Adopt a CSS subset.** Familiar syntax; the path `r3bl_tui` and `revue` took.
- **SCSS-like DSL** with nesting and variables.
- **Own TUI-specific language** designed around cells rather than pixels.

#### Reasoning

Every text language obliges you to own a parser, an error-reporting story, a
resolution order, and a runtime type-erasure boundary — permanently, across
every version. That tax is only worth paying if someone who cannot recompile
needs to write styles.

Once theme-file loading moved to the application layer (D1.2), nobody in that
position remained. The requirement that justified the language disappeared, so
the language did too.

#### Consequences

The original framing —
*“adopt the whole CSS spec or write my own styling language?”* — resolves to
**neither**. What remains is a typed property table with a defined merge
operation.

Individual CSS *semantics* are still adopted or rejected case by case; see
[Domain 5][d5.1]. It is the syntax and the resolution machinery that are gone.

### D1.2 — Theme files belong to the application, not the framework

**Status:** accepted

The framework guarantees that `Style` values can be constructed and composed at
runtime. An application that wants user-editable themes writes its own config
format and its own resolver, producing `Style` values it passes to component
style props.

#### Alternatives

- **Framework-owned theme loading** with a standard file format, selector
  matching and precedence rules.
- **No runtime theming at all** — styles are compile-time constants only.

#### Reasoning

Framework-owned theming means the framework must arbitrate between a theme file
and a component's own styles, which means precedence rules, which means a
cascade — the thing D1.1 deleted. The second option fails a stated requirement.

Pushing resolution to the application keeps the framework's obligation to
exactly one thing: `Style` must be ordinary constructible data.

#### Consequences

`Style` cannot be a macro-only or opaque type. It needs public fields or a full
builder API, and a `merge` operation with documented semantics. See [D2.2][d2.2]
and [D2.3][d2.3].

### D1.3 — Palette quantization is free and therefore kept

**Status:** accepted

Snapping an application's colours to a named palette (a Catppuccin flavour, say)
is supported as one more target of the existing capability-lowering path — not
as a separate feature.

#### Alternatives

- **Drop it** as an over-constraining nice-to-have.
- **Build it separately** as a palette-mapping layer above the colour system.

#### Reasoning

Colours already stay symbolic until paint time and are lowered against a
capability profile ([Domain 7][d7.1]). “Quantize to Catppuccin” is the same
operation as “quantize to 256 colours” with a different target set. It reuses
the code path rather than adding one.

It was offered as droppable if constraining. It constrains nothing.

### D1.4 — Hot reload means whole-application dev reload, not a style watcher

**Status:** accepted

A rebuild on the order of a second is acceptable for a style change. The
framework does not watch style files.

#### Alternatives

- **Style-file watcher** with millisecond feedback, which would have required
  the text format from D1.1.
- **Constrain style syntax toward literals** so a template-diffing hot reload
  (Dioxus RSX-style) could stream style changes without recompiling.

#### Reasoning

Millisecond *runtime* responsiveness — hover, click, focus feedback — is
delivered by [D3.1][d3.1] and has nothing to do with the dev loop. Once those
two axes were separated, the dev-loop latency requirement relaxed to a normal
rebuild.

#### Consequences

Dioxus's Subsecond hot-patching is the closest prior art. As of the material
reviewed, it only tracks the *tip* crate — edits inside a workspace dependency
are not registered, which is precisely the case when you are the framework
author editing the framework. Verify against the current release before building
a dev loop on it.

**Domain 2: The Style type and how it is authored.** One property table covering
paint and layout, partial by construction, merged by argument order.

### D2.1 — One `Style` type holds both paint and layout properties

**Status:** accepted

A single property table contains `fg`, `bg`, `bold`, `border` alongside
`padding`, `width`, `flex_grow`, `display`. Every property carries a static
classification: `Paint`, `Layout`, or `Both`.

#### Alternatives

- **Split systems** — layout as typed props on the node, style as paint-only.
  Simpler to implement, and roughly what `ratatui`-adjacent designs do.

#### Reasoning

Users think of padding and background as one concern, and some properties
genuinely are both: `padding` moves the box *and* changes the area `bg` fills. A
split also breaks slot-based override ([D4.3][d4.3]) the moment anyone wants to
restyle spacing.

#### Consequences

The classification is what drives the two dirty bits in [D3.2][d3.2]: the layout
solver only wakes for properties that can move a rectangle. Any layout-affecting
input that lives *outside* `Style` would bypass that machinery — which is why
`text_wrap` is a style property ([D8.6][d8.6]).

### D2.2 — Every property is tri-state: `Unset` / `Inherit` / `Value`

**Status:** accepted

`Style` is partial by construction. A property is either unspecified, explicitly
inheriting from the parent, or carrying a value.

#### Alternatives

- **`Option<T>` per property** — partial, but no way to say “explicitly
  inherit”.
- **Plain `T` with a `Default` impl** — simplest, smallest.

#### Reasoning

Plain `T` makes override *unimplementable*: you cannot distinguish “the caller
didn't mention `bg`” from “the caller explicitly set `bg` to the default value”,
so merge has no way to know which side wins. This is the single most
consequential representation decision in the system.

`Inherit` is separate from `Unset` because inheritance is opt-out for paint
properties and opt-in for others — the CSS `inherit` keyword applied to a
non-inherited property.

### D2.3 — Merge is last-write-wins per property, in argument order

**Status:** accepted

`a.merge(b)` takes every set property from `b` and leaves `a`'s value wherever
`b` is `Unset`. There is no specificity and no `!important`.

#### Alternatives

- **CSS specificity** — weights by selector shape.
- **Source-order cascade** with an escalation escape hatch.

#### Reasoning

This is the one idea worth importing from StyleX, and it survives translation to
Rust intact. Precedence is visible at the call site as argument order; there is
nothing to escalate against, so no `!important` is needed. CSS specificity
exists to arbitrate between selectors, and there are no selectors here.

#### Consequences

Component authors write merge chains explicitly — see [D3.5][d3.5]. Reading
precedence is reading Rust, not consulting a specificity table.

### D2.4 — Two authoring forms: the `style!` macro and the builder

**Status:** accepted

`style! { bg: Surface, pad_x: 2, min_width: 20 }` is the idiomatic literal form
and is `const`-evaluable when all values are literals. The builder
(`Style::new().bg(..)`) is the runtime and composition API.

#### Alternatives

- **Builder only** — no macro, no new syntax to learn or maintain.
- **Macro only** — one way to author, but no runtime construction.

#### Reasoning

The builder is non-negotiable because [D1.2][d1.2] requires applications to
build styles from config at runtime. The macro is worth its cost because it
reads like the CSS people already know and hoists to a constant, which is the
second useful idea from StyleX: module-level style constants merged in order at
the use site.

#### Consequences

StyleX's *atomic class compilation* is explicitly rejected. It exists to
deduplicate a stylesheet shipped over a network and to exploit the browser's
CSSOM. There is no network and no CSSOM here. Take the merge semantics; leave
the compiler.

### D2.5 — No flattened shorthand props on primitives

**Status:** accepted

`<Box style={s}>` is the only way to style a node. There is no
`<Box bg=Blue padding=1>`.

#### Alternatives

- **Shorthand on primitives only**, with a documented rule for what
  `<Box bg=Blue style={s}>` means when `s` also sets `bg`.
- **Shorthand everywhere**, including components.

#### Reasoning

Named style slots ([D4.3][d4.3]) mean a component may expose several styleable
regions. Flattening would require `header_bg`, `header_padding`, `row_fg` — the
cross product of slots and properties. Since the style object must be the unit
of transfer anyway, shorthand would be a second, inconsistent system layered on
top.

The cost is real: the 80% case is more verbose to write. The `style!` macro is
what makes that acceptable.

**Domain 3: Reactivity and change propagation.** How a signal change reaches the
screen without rebuilding the tree — and the Rust-specific ownership questions
that JavaScript frameworks never have to answer.

### D3.1 — Node-level targeted write

**Status:** accepted

A node's style may come from a reactive closure. When a dependency changes, an
effect re-runs *that closure only*, produces a fresh `Style`, writes it into the
node's style slot, and marks the node dirty. The component function does not
re-run and the tree is not rebuilt.

#### Alternatives

- **A — React model.** Re-run the component, build a new tree, diff it against
  the old, apply the difference.
- **C — per-property signals.** Every property is its own reactive cell; only
  the changed one recomputes.

#### Reasoning

Model A re-runs user code and allocates a tree to discover that one field
changed, and it puts node identity and local state at risk. Model C costs
roughly 30–50 reactive graph nodes per element; at a thousand elements the graph
bookkeeping exceeds the thing it optimises, because a terminal framebuffer is
only 10–30k cells and is diffed cell-wise before any bytes are emitted.

In a browser, fine-grained style updates matter because touching the DOM is
expensive and crosses a process boundary. Here the renderer is owned, so that
asymmetry does not exist. Model B delivers the property that actually matters —
*a style change never re-runs the component body* — for one struct write.

#### Consequences

Recomputing all ~40 properties of one node on every change is deliberate and
cheap. The granularity of reactivity is the node, not the property.

### D3.2 — Two dirty bits, plus a subtree bit for inheritance

**Status:** accepted

Each node carries `paint_dirty` and `layout_dirty`, set according to the changed
property's `Paint`/`Layout`/`Both` classification. A third bit,
`subtree_paint_dirty`, covers inherited-property changes.

#### Alternatives

- **A single dirty bit** — any change triggers relayout and repaint.
- **Walk the subtree** on an inherited change, marking each descendant.

#### Reasoning

A single bit would relayout on every colour change, which is the common case and
the cheapest one. Walking the subtree on inherited changes is O(subtree) and
destroys the targeted-write property from D3.1.

Paint is already a tree descent, so one bit set on an ancestor is naturally
honoured by the descent — O(1) to set, no separate traversal.

#### Consequences

A third invalidation class exists at the global level: a terminal profile
change. See [D8.5][d8.5].

### D3.3 — The node owns its style effect

**Status:** accepted

Dropping a node drops the effect that writes into it.

#### Alternatives

- **Solid-style ownership tree** — the effect belongs to the component's
  reactive owner and is disposed on unmount, holding a weak handle to the node.

#### Reasoning

Solid's ownership tree exists so that effects created by
*user code inside a component* are disposed on unmount. Style effects are
created by the framework at node-build time, so they are naturally node-scoped.
Any arrangement where the effect can outlive its node admits stale writes into
dead slots — a bug class that is miserable to trace through a reactive graph.

### D3.4 — Nodes live in a slotmap arena, addressed by `NodeId`

**Status:** accepted

The effect holds a `NodeId` and a handle to the scheduler. Writes are index
operations.

#### Alternatives

- **`Rc<RefCell<Node>>` tree** with parent and child pointers.

#### Reasoning

Reactive propagation is reentrant by nature: an effect writes to a node, which
marks a parent dirty, which may be mid-traversal. With `RefCell` that is a
runtime `already borrowed` panic waiting to happen. An arena removes aliasing
entirely and also makes the parent-pointer walks and the two-pass layered layout
([D6.3][d6.3]) tractable.

#### Consequences

Retrofitting this later means rewriting every traversal in the framework. It is
a foundational choice, not an optimisation.

### D3.5 — Merging is done explicitly in component code

**Status:** accepted

A component author writes `BASE.merge(theme.card()).merge(props.style)`. The
framework provides `merge` and the state signals; it does not orchestrate.

#### Alternatives

- **Framework-managed merge** with a registry of slot defaults and documented
  precedence.

#### Reasoning

A framework-owned merge must know slot names, default registries and precedence
rules. That is a cascade, spelled in Rust — the thing [D1.1][d1.1] deleted.

Interactive state follows the same rule: `if hovered() { s = s.merge(HOVER) }`
is ordinary reactive code. The framework's entire job is exposing the flag as a
signal ([D4.4][d4.4]).

**Domain 4: Inheritance, states and composition.** How styles flow down the
tree, how a third-party component gets restyled, and how interactive state is
expressed without pseudo-classes.

### D4.1 — Paint properties inherit down the tree

**Status:** accepted

Colour and text attributes inherit like CSS `color`. Layout properties do not.

#### Alternatives

- **No inheritance** — every node states everything explicitly.
- **Inheritance only via theme context**, never structurally.

#### Reasoning

Setting a panel's colour and having its text follow is the single most common
styling gesture in a terminal UI. Without inheritance it requires threading
colour through every leaf.

### D4.2 — Inheritance is shared by pointer, not copied down

**Status:** accepted

Each node holds an `Rc<Inherited>`. A node that overrides nothing shares its
parent's record; a node that overrides something allocates a new one. Paint
reads `own_style` overlaid on `inherited`.

#### Alternatives

- **Resolve eagerly** — copy inherited values into each node during a top-down
  pass.
- **Resolve lazily at paint** by walking up the parent chain per property.

#### Reasoning

Copying makes a parent's `fg` change an O(subtree) invalidation walk, which
destroys the targeted-write property of [D3.1][d3.1]. Walking up at paint time
turns every property read into a chain traversal.

Sharing by pointer means a parent change swaps one `Rc` and every sharing
descendant observes it with zero per-node work. This is essentially the
computed-style sharing browsers use.

#### Consequences

The cells still have to be repainted — the screen genuinely changed. That is
what `subtree_paint_dirty` is for, and it costs one bit on one ancestor.

### D4.3 — Named style slots are a component's public styling contract

**Status:** accepted

A component exposes `style`, `header_style`, `row_style`, `selected_row_style`
and so on as ordinary typed props. A theme context provider covers cross-cutting
defaults so that “everything uses my accent” does not require passing forty
props.

#### Alternatives

- **A single `style` prop.** Reaches the outer box only; a component's internals
  stay unreachable and users fork the crate.
- **A `::part()`-style escape hatch** — terse, reaches anything.

#### Reasoning

Third-party restyling is a hard requirement: a shipped `DataTable` must be
restyleable without patching the crate. It is also the historical origin of CSS
specificity, `!important`, and StyleX's entire merge-order design — so it needs
an answer, not an omission.

`::part()` reintroduces string matching, runtime failure modes, and the parser
deleted in D1.1. Slots are verbose but typed, discoverable through rustdoc, and
checked at compile time.

#### Consequences

Verbosity is the accepted cost. It is also why shorthand props were rejected
([D2.5][d2.5]) — flattening does not survive contact with slots.

### D4.4 — Interactive state is signals, not pseudo-classes

**Status:** accepted

The framework maintains per-node `hovered`, `focused`, `active`, `disabled`
flags and exposes them as signals. There is no pseudo-class matching engine.

#### Alternatives

- **Pseudo-class selectors** as the primary model, CSS-style.

#### Reasoning

CSS invented `:hover` because there was no cheap way to run code on every mouse
move. With fine-grained reactivity that constraint does not exist —
`if hovered() { .. }` is just a closure re-running, which is exactly the
mechanism from D3.1.

This was originally specified alongside theme-file state selectors. When theming
moved to the application layer ([D1.2][d1.2]), the selector half became
unnecessary — an application's own resolver can express state however it likes.

### D4.5 — Hover styles require a keyboard-focus equivalent; the framework lints

**Status:** accepted

Using a hover style without a corresponding focus style is a lint, not an error.

#### Alternatives

- **Automatic fallback** — a hover style implicitly applies on focus.
- **Silence** — accept that hover sometimes does nothing.

#### Reasoning

Hover depends on mouse reporting, which is exactly what the SSH and multiplexer
environments in the degradation matrix make unreliable. A UI whose only
affordance is a hover style becomes invisible in those environments.

Automatic fallback was rejected because hover and focus are not always the same
intent, and silent substitution produces surprising visuals. A lint puts the
decision in front of the developer without taking it for them.

**Domain 5: Layout model, units and the box model.** Where CSS semantics are
adopted, where they are narrowed, and the three places the terminal has a better
answer than the web does.

### D5.1 — Flexbox family, via Taffy's low-level API, over an owned node tree

**Status:** accepted

Taffy supplies the layout algorithms. The framework keeps its own node tree and
drives Taffy through its low-level interface.

#### Alternatives

- **Hand-rolled flexbox.** Full control, no dependency.
- **Ratatui-style constraint layout.** Simpler, terminal-native, less
  expressive.
- **Taffy's high-level tree API** — let Taffy own the nodes.

#### Reasoning

Taffy implements Block, Flexbox and CSS Grid faithfully to the specifications,
so MDN documentation transfers directly — a real benefit given the framework's
stated goal of resembling web frameworks. Taffy's own guidance recommends the
low-level API for embedders that already have a node tree, which is the case
here ([D3.4][d3.4]).

#### Consequences

**Taffy does not implement text layout.** Leaf measurement is supplied by the
embedder, and in a terminal that is the genuinely hard part — grapheme
segmentation, wide characters, emoji width disagreement. Taffy solves perhaps
60% of the layout problem, not 95%. See [Domain 8][d8.1].

### D5.2 — Four units: `Cells`, `Percent`, `Fr`, `Auto`

**Status:** accepted

Nothing else. `min_*` and `max_*` exist as properties taking these units.

#### Alternatives

- **The CSS unit vocabulary** — `px`, `em`, `rem`, `vh`, `ch`.
- **`calc()` and `clamp()`** as unit expressions.

#### Reasoning

There is no font size in a terminal, so most of CSS's unit vocabulary is
meaningless; each one adopted would be a permanent API whose behaviour must be
defined and defended. `calc()` and `clamp()` exist because CSS cannot compute —
Rust can, so an application does the arithmetic and passes a value.

`min_*`/`max_*` are properties rather than unit expressions and are retained:
flexbox is not usable without them, since `flex_grow` with no ceiling lets one
long label consume an entire row.

### D5.3 — `padding: 1` means one cell, with no aspect compensation

**Status:** accepted

Units are literal. A cell is roughly twice as tall as it is wide, and the
framework does not hide that. `pad_x` and `pad_y` shorthands exist; the 2:1
convention lives in the widget library's defaults, not in the layout engine.

#### Alternatives

- **Automatic compensation** — `padding: 1` resolves to two columns and one row
  so it looks symmetric.
- **A global aspect knob** the application sets once.

#### Reasoning

Cell aspect ratio is font- and terminal-dependent, not reliably 2:1, so any
compensation factor is a guess baked into layout. It also breaks the moment a
user mixes `padding=1` with `padding_left=3` and gets two different unit
meanings in one declaration.

Convention in the component layer; honesty in the layout layer.

### D5.4 — Children tile their parent exactly; sibling sizes may differ by one cell

**Status:** accepted

Round absolute edges to integers, then derive each child's size as
`right_edge − left_edge`. Rounding errors cannot accumulate and children always
fill the parent exactly.

#### Alternatives

- **Round sizes independently** and accept gaps or overflow — three children at
  33.3% of 80 cells give 78 or 81.
- **Use Taffy's built-in rounding** unmodified.

#### Reasoning

A one-pixel gap in a GUI is a hairline. A one-cell gap in a terminal is a hole.
Bevy's history is the cautionary tale: they disabled Taffy's rounding, added
ad-hoc replacements, and the visible narrow lines in their UI were gaps caused
by coordinate rounding errors — the hacks were eventually removed.

Taffy exposes rounding as a separable pass (`RoundTree` / `round_layout`), so
its algorithms can be kept while the rounding rule is replaced with a
cell-appropriate one.

#### Consequences

**Unverified:** Taffy's exact `round_layout` algorithm was not read. It may
already round absolute coordinates, in which case the default suffices. Read the
source before writing a replacement.

### D5.5 — `border-box` only, and not configurable

**Status:** accepted

`width: 20` means twenty cells on screen, inclusive of padding and border.

#### Alternatives

- **Support both**, defaulting to `border-box`.
- **CSS's default**, `content-box`.

#### Reasoning

`content-box` is so widely regretted that `* { box-sizing: border-box }` appears
in essentially every CSS reset written. There is no backward-compatibility
obligation here, and offering both means every component author must consider
both.

Removing the option removes a class of bug rather than a capability.

### D5.6 — A border is exactly one cell; style is per-box, sides toggle presence

**Status:** accepted

There is no `border_width`. What varies is the glyph set — single, double,
rounded, thick, ASCII, none — chosen per box. Individual sides may be turned on
or off.

#### Alternatives

- **Per-side border styles**, resolving corners on a best-effort basis.
- **Per-side styles with an error** on unrepresentable junctions.

#### Reasoning

A border cannot be thicker than a cell, so width is not a meaningful axis.
Per-side styles fail on a character-set constraint rather than an implementation
one: where a double top meets a single left,
**the Unicode box-drawing block may contain no glyph for that junction**.
Best-effort resolution produces silently wrong corners; erroring produces a
runtime failure for something that should not have been expressible.

### D5.7 — `overflow: hidden` is the default, implemented as clip-at-paint

**Status:** accepted

Content is clipped to the node's rectangle. `visible` does not exist. Scrolling
is deferred, but clipping must be applied during paint, never by clamping
children during layout.

#### Alternatives

- **CSS's default, `visible`.**
- **Clamp at layout** — tell the solver children cannot exceed the parent.
- **Ship `scroll` in v1.**

#### Reasoning

`visible` is actively dangerous without a compositor: overflowing content paints
over siblings in whatever order paint happened to run, which is a debugging
nightmare with no z-buffer to arbitrate.

Clamping at layout produces output identical to clipping today and
*permanently forecloses scrolling*, because the scrollable extent is precisely
the amount by which a child's natural size exceeds the viewport. Lay children
out at natural size, clip at paint, and adding scroll later is an offset plus
input handling.

#### Consequences

**Deferred, not foreclosed.** TUI applications are overwhelmingly lists; expect
scroll in v2. The one line of discipline is: natural sizes in the solver,
clipping in the painter.

**Domain 6: Overlays and layering.** What replaces `overflow: visible` once it
is gone — dropdowns, tooltips and modals have to escape their parent somehow.

### D6.1 — A `Layer` portal primitive, not `overflow: visible`

**Status:** accepted

A portal lifts a subtree out of the normal tree and paints it into a separate
layer with its own root rectangle. Clipping remains absolute within each layer.

#### Alternatives

- **Re-admit `overflow: visible`** for overlay cases only.

#### Reasoning

Removing `visible` ([D5.7][d5.7]) left dropdowns, tooltips and modals with no
way to escape their parent — a hole that had to be filled deliberately rather
than by reintroducing the mechanism just rejected.

With portals, no one ever has to reason about whether a given node escapes its
ancestor's clip. It either is in this layer or it is not.

### D6.2 — Ordered layers, not `z-index`

**Status:** reserved

Layer ordering is a stable sort key. v1 ships a single overlay layer above the
base; the key is designed as `(Layer, i32)` so finer ordering can be added
without redesign.

#### Alternatives

- **Full CSS `z-index`** with stacking contexts.
- **A fixed enum** — Base, Overlay, Modal, Tooltip — with no numeric component.

#### Reasoning

CSS `z-index` requires stacking contexts, and stacking contexts interacting with
`opacity`, `transform` and `position` to trap children are one of the genuinely
notorious complexity sinks in the whole specification.

A `(Layer, i32)` sort key is the safe generalisation: it grows to arbitrary
ordering without ever growing into stacking-context semantics. *That* is what is
reserved for later — not CSS `z-index` itself, which cannot be added on top of
this without becoming the thing it replaced.

### D6.3 — The layout driver is two-pass from day one

**Status:** accepted

Solve the base layer, collect portal anchors, then solve each overlay layer
against its anchor rectangle, then paint layers in order. v1 ships centred
modals, which need no anchor.

#### Alternatives

- **Single-pass v1**, rewriting the driver when anchored overlays arrive.

#### Reasoning

An anchored dropdown must know its trigger's resolved rectangle, which does not
exist until the base pass finishes. Building the second pass later is a rewrite
of the driver rather than an addition to it — the same category of retrofit cost
as clip-at-paint or the measure signature.

#### Consequences

Centred modals work in a single pass, so v1 can ship the capability without ever
exercising the second one. The cost is paid once, in structure.

**Domain 7: Colour and capability degradation.** One interface for the
developer; the framework absorbs the difference between a modern terminal and a
16-colour session over SSH inside tmux.

### D7.1 — Colours stay symbolic until paint

**Status:** accepted

A `Style` holds descriptors — `Accent`, `Error`, `Base16(4)`, `Rgb(..)` — not
resolved output. Developers write one colour vocabulary; the framework degrades
it.

#### Alternatives

- **Concrete RGB at authoring time**, degraded at emit.
- **Per-tier colour APIs** the developer selects between.

#### Reasoning

Concrete RGB at authoring time destroys the information degradation needs: once
`Accent` has become `#7C6AE8`, nothing downstream knows it was semantically an
accent, and it cannot be mapped onto a user's base16 palette or a named flavour.
Per-tier APIs push the matrix onto every developer.

#### Consequences

This is also what makes [D1.3][d1.3] free: a named palette is one more
resolution target for the same symbols.

### D7.2 — Lowering is two steps, and quantization comes last

**Status:** accepted

<!-- rumdl-disable-next-line MD013 -->
`symbolic → resolve against palette → Rgb → interpolate in Oklab → quantize to tier → escape sequence`.

#### Alternatives

- **Quantize early**, then interpolate within the tier's colour space.
- **Interpolate in sRGB** rather than a perceptual space.
- **No colour interpolation at all.**

#### Reasoning

A symbol cannot be interpolated, so resolution must precede animation.
Quantizing before interpolating means a 200ms fade on a 16-colour terminal steps
through whatever the nearest palette entries happen to be — visible garbage
rather than a fade. sRGB interpolation produces muddy midpoints; Oklab is
perceptually uniform and the midpoints look like midpoints.

#### Consequences

This ordering is why the animator sits where it does in the pipeline
([D9.1][d9.1]).

### D7.3 — One `TerminalProfile` holds every capability

**Status:** accepted

Colour tier, width oracle, mouse support and protocol support live in a single
profile object detected at startup. Degradation targets: truecolor, 256, 16,
monochrome, plus optional named palettes.

#### Alternatives

- **Separate capability objects** per concern.
- **Environment-variable sniffing** at each call site.

#### Reasoning

Colour tier and width measurement are the same kind of thing — a negotiated
agreement with the other end of the pty that can change when a session is
reattached. Keeping them together means one detection path, one invalidation
path, and one generation counter ([D8.5][d8.5]).

The environment also changes styling with no human involved: `NO_COLOR`, `TERM`
tiers, background-colour detection, the user's base16 palette. The profile is
where that actor lives.

**Domain 8: Text measurement and the width oracle.** The hardest correctness
problem in the system, and the one Taffy does not solve. Folded in from a
dedicated research session.

**Provenance.** This domain consolidates a separate research session on terminal
display width. Its unverified items are carried through as unverified rather
than promoted to decided facts — see D8.9.

### D8.1 — Display width is an agreement, not a property of a string

**Status:** accepted

The framework treats width as negotiated state, not as a pure function of text.

#### Alternatives

- **Treat `unicode-width` as ground truth** and move on.

#### Reasoning

Four parties can disagree: the Unicode version each side compiled against, the
measurement model (per-codepoint versus per-grapheme-cluster — `👩‍🌾` measures 4
or 2 depending), per-terminal quirks around ambiguous width and variation
selectors, and multiplexers, which are themselves emulators with their own width
logic sitting in the middle.

Survey evidence: one ZWJ cluster reported as 2, 4, 5 and 6 columns across
terminals; `ucs-detect` across ~35 terminals found 23 distinct implementations
of which codepoints are wide and 19 distinct implementations of ZWJ emoji width.

### D8.2 — A layered width oracle, not a width function

**Status:** accepted

Cluster-aware table lookup as the default; CPR probing at startup for ground
truth; DEC mode 2027 as an upgrade-only signal; OSC 66 behind a capability flag.
Unmeasurable clusters are clamped to two cells or replaced with U+FFFD.

#### Alternatives

- **Static per-codepoint table** (`unicode-width`) — wrong for exactly the
  content this project must handle.
- **Static cluster table only** — correct in modern terminals, blind to legacy
  ones.
- **OSC 66 as the primary path** — architecturally correct, but Kitty and Foot
  only as of the research date.

#### Reasoning

Each strategy has a different failure mode and none is sufficient alone. CPR
probing is the only method that measures ground truth and the only one that sees
through tmux, at the cost of a round-trip per probe. Mode 2027 is useful as an
upgrade signal and useless as a downgrade signal — capable terminals frequently
do not answer the query at all, so silence must never be read as a negative.

Clamping is evidence-backed rather than a shortcut: `wcwidth` 0.8.0 adopted a
two-cell ceiling per grapheme cluster after measuring that grapheme-aware
terminals rarely advance further.

#### Consequences

Rendering something known to corrupt the grid is worse than rendering a
replacement character. Hostile input — Zalgo, long virama chains, standalone
regional indicators — is substituted, not measured.

### D8.3 — The oracle is injected at every width-consuming site

**Status:** accepted

A trait object reaches truncation, wrapping, cursor placement, alignment and
mouse hit-testing. Layout and paint share one authority.

#### Alternatives

- **A free function** called wherever width is needed.
- **Separate measurement per stage**, each tuned to its needs.

#### Reasoning

If any call site reaches for `unicode_width::UnicodeWidthStr::width` directly,
the layering is defeated silently. If layout and paint ever disagree, the result
is the ghost-character corruption the whole system exists to prevent — and it
will be intermittent and terminal-specific, the worst possible bug profile.

### D8.4 — Leaf measurement takes available space from day one

**Status:** accepted

The measure signature accepts an available-space argument and returns
min-content and max-content sizes, even while v1 ignores the argument.

#### Alternatives

- **A parameterless `measure(&self) -> Size`**, changed when wrapping arrives.

#### Reasoning

Without wrapping, a text leaf is one row tall and its size depends on nothing.
With wrapping, *height depends on available width* — which changes the signature
at every leaf and every call site in the layout driver. Taffy's measure API
already passes available space for this reason.

Flexbox additionally needs both min-content (widest unbreakable run) and
max-content (the whole string) to resolve `flex_grow`, so one number was never
enough.

<!-- rumdl-disable-next-line MD013 -->
### D8.5 — The profile is frozen at startup in v1, with a generation counter built now

**Status:** deferred

Probe at startup, block until the calibration set completes, then freeze. Every
cached measurement records the profile generation it was taken under; a stale
generation forces remeasurement. A profile change triggers a global relayout.

#### Alternatives

- **Full mid-session re-measurement in v1** — handle tmux attach/detach and late
  protocol responses.
- **Freeze with no seam** — simplest, but every cached-measurement site must be
  found later.

#### Reasoning

Disaggregate what a profile change invalidates: a colour-tier change needs a
repaint only; mouse support changes nothing visual;
**only the width oracle invalidates measurements**, and that fires rarely — at
startup, or on reattach.

Rare plus globally-invalidating means the simplest implementation is correct:
drop cached measurements, mark the root layout-dirty, relayout. On a tree
bounded by a terminal's cell count that is sub-millisecond. The real question
was never the algorithm but whether the architecture has somewhere to put the
call, given that [D3.1][d3.1] made all invalidation node-local.

#### Consequences

The generation counter turns “invalidate everything” into a data comparison
rather than control flow threaded through the tree. v1 limitation: tmux attach
mid-session is unhandled, documented rather than lurking.

### D8.6 — Wrapping: `Char` in v1, approximate `Word`, UAX #14 in v2

**Status:** deferred

`text_wrap` lives in `Style` and is `Layout`-classified. `text_overflow` is
`Paint`-classified, since the box is already sized.

#### Alternatives

- **No wrapping in v1** at all.
- **Proper UAX #14 line breaking** immediately.
- **Wrapping as a Text widget prop** rather than a style property.

#### Reasoning

`Char` wrap is genuinely trivial given grapheme segmentation and the oracle, and
it is correct for every script — merely ugly for prose. `Word` wrap by
whitespace is ~50 lines but **degenerates completely for CJK**, which has no
spaces and wraps at nearly any character; since arbitrary user text including
CJK is a hard requirement, naive word wrap must be documented as approximate
rather than presented as done.

Keeping it in `Style` follows from [D2.1][d2.1]: a layout-affecting input
outside the property table would bypass the classification and the dirty bits.

#### Consequences

Omitting wrapping entirely would mean no paragraphs, no help text, no multi-line
errors and no log lines. Together with scroll, that is most of what TUI
applications display.

### D8.7 — RTL and bidirectional text are out of scope for v1, and not foreclosed

**Status:** deferred

The cell-writer API is indexed by position rather than assuming append order, so
bidirectional reordering remains possible.

#### Alternatives

- **Design for bidi now.**
- **Rule it out permanently** and simplify accordingly.

#### Reasoning

Bidi is a large, self-contained problem that interacts with cursor placement,
selection and hit testing as much as with rendering. Deferring it is reasonable;
assuming left-to-right append order throughout the cell writer would make it
unreachable, which is not.

### D8.8 — Absolute cursor positioning per run or per line

**Status:** accepted

The renderer emits `CUP` rather than relative movement derived from a computed
width.

#### Alternatives

- **Relative cursor movement**, which is fewer bytes.

#### Reasoning

This is the *bounded damage* property: when a width guess is wrong, corruption
stays in that cell instead of desynchronising the rest of the line and
everything after it. Given that D8.1 establishes some guesses will be wrong,
containing the blast radius matters more than byte count.

### D8.9 — Carried-forward unverified items

**Status:** unverified

Four claims from the width research were reasoned or dated rather than
confirmed, and are recorded as open.

#### Alternatives

- Whether current `unicode-width` handles VS15/VS16 presentation selectors — the
  criticism found may predate recent releases.
- Whether librio's `cluster_width` is published to crates.io or in-tree only.
- Ratatui's current internals, including where and how it computes width —
  reasoned from general architecture, not read.
- Ghostty's OSC 66 status, parse-only as of 1.3.0 (March 2026); may have
  advanced.

#### Reasoning

These are load-bearing for [D10.2][d10.2] in particular. The conclusion there
holds on independent grounds, but the ratatui-specific argument should not be
made in public until the source has been read.

**Domain 9: Animation and transitions.** Designed in structurally, enabled
narrowly — and one capability deliberately left out on the grounds that the cell
grid makes it mostly pointless.

### D9.1 — The animator sits between resolution and layout

**Status:** accepted

Order: merge and inherit produce `target_style`; the animator reads it and
writes `presented_style`; layout and paint both read `presented_style`.

#### Alternatives

- **After layout** — only paint properties could ever animate, which is cheaper
  and more predictable.

#### Reasoning

Placing the animator before layout costs nothing today — layout simply reads a
different field — and is the only position from which an interpolated layout
property could ever feed the solver. Placing it after would make layout
animation structurally impossible rather than merely disabled.

### D9.2 — Every node carries two style slots

**Status:** accepted

`target_style` and `presented_style` exist from v1, even though v1's
interpolator simply copies one to the other.

#### Alternatives

- **One slot** until animation ships.

#### Reasoning

Every write path in the framework touches the node's style slot. Adding a second
slot later means revisiting all of them and deciding, at each, which one was
meant. Reserving both now costs a field and a memcpy.

### D9.3 — v1 animates paint properties only

**Status:** deferred

The `Paint`/`Layout`/`Both` classification gates what is animatable. Enabling
layout animation later is a flag change, not a re-plumb.

#### Alternatives

- **Animate everything immediately.**
- **No interpolation at all**, only instant state changes.

#### Reasoning

An in-flight layout property means running the solver every frame for that
subtree, which forfeits the event-driven layout that D3.2's dirty bits exist to
provide. Paint-only keeps layout event-driven while the structure remains ready.

### D9.4 — Layout animation is deferred on quantization grounds

**Status:** deferred

Small-delta layout animation is not worth building; large-delta panel and drawer
motion remains worthwhile later.

#### Alternatives

- **Build layout tweening now** for parity with web frameworks.
- **Rule it out permanently.**

#### Reasoning

A `padding` easing from 0 to 4 has exactly five reachable states, so tweening it
produces a five-frame stutter — and the same result is already achievable by
flipping a signal and letting the existing dirty machinery relayout. The
framework's tweening adds nothing at that scale.

The argument scales with magnitude, though: a sidebar sliding 0→40 cells has
forty steps and reads as smooth motion. Those are the layout animations TUI
users actually want, so the capability is deferred rather than rejected.

#### Consequences

Noted but not planned: horizontal eighth-block glyphs (`▏▎▍▌▋▊▉`) give eight
sub-positions per cell for a moving edge, so a sliding boundary can be smoother
than the grid. It works for solid fills and edges and cannot work for text.

**Domain 10: The pipeline and the renderer.** Where the styling layer actually
lives — the original question — and what it implies about building on ratatui.

```text
COMPILE TIME
  style!{…}  ──▶ const Style   (partial, tri-state)

ONCE PER TREE BUILD
  component fn ──▶ nodes in slotmap arena
                   each holds: static Style │ reactive closure

PER CHANGE          (targeted write — no tree rebuild)
  ① merge      slot default ◀ theme ctx ◀ passed style ◀ state
               ──▶ node.target_style          [D2.3, D3.5]
  ② inherit    node.inherited: Rc<Inherited>    [D4.2]

PER FRAME
  ③ animate    target ──interpolate──▶ presented   [D9.1]
  ④ layout     presented[Layout|Both] ──▶ taffy ──▶ integer edges
  ⑤ paint      presented[Paint|Both] + TerminalProfile ──▶ cells
  ⑥ diff       cell buffer diff ──▶ CUP + SGR bytes
```

### D10.1 — The styling layer is not a separate compilation stage

**Status:** accepted

Styles are values resolved at stages ① and ② and consumed at ④ and ⑤. There is
no separate compilation pass and no intermediate artifact analogous to a
stylesheet.

#### Alternatives

- **StyleX-style precompilation** — compile styles to atomic classes, attach
  them to nodes before rendering.
- **Resolution during node-tree construction**, baking final values into nodes.

#### Reasoning

Atomic-class compilation exists to deduplicate a stylesheet shipped over a
network and to exploit a CSSOM that already implements the cascade. Neither
exists here — there is no wire format and the renderer is owned end to end.

Baking values at construction time is incompatible with [D3.1][d3.1], which
requires the style to be rewritable without rebuilding the node.

#### Consequences

This answers the original framing directly: styling is neither a separate
compiler nor part of node-tree compilation. It is a value written into a live
node by an effect.

### D10.2 — A custom renderer rather than building on ratatui

**Status:** accepted

The framework owns the cell grid, the frame diff and the byte stream.

#### Alternatives

- **Build on ratatui**, which already provides a cell grid, frame diffing and
  absolute positioning.

#### Reasoning

The payoff is *not* obtaining a cell grid — ratatui has one, and arguing
otherwise argues for something available for free. The payoff is ownership of
four things: the width oracle injected into every consuming path ([D8.3][d8.3]);
simultaneous control of the cell model and the outgoing bytes, which mode 2027
negotiation and OSC 66 emission both require; per-cell provenance recording how
a width was determined, so suspect cells can force full-line repaints; and the
ability to re-derive layout when capabilities change ([D8.5][d8.5]).

This session's decisions compound that: an owned dirty-bit classification,
two-pass layered layout, paint-time symbolic colour lowering, and `Rc`-shared
inherited style.

#### Consequences

**Caveat.** The claims about where ratatui computes width were reasoned from its
general architecture, not verified against source ([D8.9][d8.9]). The conclusion
holds on the other four grounds; the ratatui-specific argument should be checked
before it is used publicly.

### D10.3 — Three invalidation classes, not one

**Status:** accepted

Node-local paint, node-local layout (plus the subtree paint bit), and global
relayout on profile generation change.

#### Alternatives

- **One global dirty flag** and a full redraw each frame.
- **Node-local only**, with no global entry point.

#### Reasoning

A full redraw each frame would work at terminal scale and would discard the
entire rationale for the node-level reactivity in D3.1. Node-local-only leaves
nowhere to put a profile change, which is the one genuinely global event in the
system.

## Examples and Interactions

```text
COMPILE TIME
  style!{…}  ──▶ const Style   (partial, tri-state)

ONCE PER TREE BUILD
  component fn ──▶ nodes in slotmap arena

PER CHANGE          (targeted write — no tree rebuild)
  ① merge      slot default ◀ theme ctx ◀ passed style ◀ state
  ② inherit    node.inherited: Rc<Inherited>

PER FRAME
  ③ animate    target ──interpolate──▶ presented
  ④ layout     presented[Layout|Both] ──▶ taffy ──▶ integer edges
  ⑤ paint      presented[Paint|Both] + TerminalProfile ──▶ cells
  ⑥ diff       cell buffer diff ──▶ CUP + SGR bytes
```

## Drawbacks

The record has no separate drawbacks: they are in each decision's Consequences,
in [Detailed design](#detailed-design).

## Alternatives

Each decision's alternatives and the reasoning against them are under it, in
[Detailed design](#detailed-design).

## Prior art

The record has no separate prior art: CSS, StyleX, React Native, Taffy, ratatui
and the others are compared in each decision's Alternatives and Reasoning, in
[Detailed design](#detailed-design).

## Unresolved questions

### 9. Unverified — check before relying on

1. Taffy's `round_layout` algorithm. May already round absolute coordinates, in
   which case the default rounding suffices and §4.1's replacement is
   unnecessary.
2. Whether current `unicode-width` handles VS15/VS16 presentation selectors. The
   criticism on record may predate recent releases.
3. Whether librio's `cluster_width` is published to crates.io or in-tree only.
4. Ratatui's internals — specifically where and how it computes symbol width.
   The argument for a custom renderer holds on other grounds (oracle injection,
   byte-stream coupling, per-cell provenance, re-measurement), but the
   ratatui-specific claim was reasoned, not read.
5. Ghostty's OSC 66 status. Parse-only as of 1.3.0, March 2026.
6. Dioxus Subsecond's tip-crate limitation, which would affect a dev loop built
   on it while editing the framework crate itself.

## Future work

### Deferred with a required discipline

Each of these is out of scope for v1 but will be foreclosed unless one specific
thing is done now.

| Capability | Discipline required now | Ref |
|---|---|---|
| Scrolling | Clip at paint; never clamp children at layout | [D5.7][d5.7] |
| Text wrapping | Measure signature takes available space and returns min/max content | [D8.4][d8.4] |
| Anchored overlays | Two-pass layout driver | [D6.3][d6.3] |
| Layout animation | Animator positioned before layout; two style slots per node | [D9.1][d9.1] |
| Mid-session reprobing | Profile generation counter on every cached measurement | [D8.5][d8.5] |
| Finer overlay ordering | Sort key shaped `(Layer, i32)`, never CSS z-index | [D6.2][d6.2] |
| RTL and bidi | Cell writer indexed by position, not append order | [D8.7][d8.7] |

[d1.1]: #d11--the-framework-provides-a-styling-type-not-a-styling-language
[d1.2]: #d12--theme-files-belong-to-the-application-not-the-framework
[d1.3]: #d13--palette-quantization-is-free-and-therefore-kept
[d2.1]: #d21--one-style-type-holds-both-paint-and-layout-properties
[d2.2]: #d22--every-property-is-tri-state-unset--inherit--value
[d2.3]: #d23--merge-is-last-write-wins-per-property-in-argument-order
[d2.5]: #d25--no-flattened-shorthand-props-on-primitives
[d3.1]: #d31--node-level-targeted-write
[d3.2]: #d32--two-dirty-bits-plus-a-subtree-bit-for-inheritance
[d3.4]: #d34--nodes-live-in-a-slotmap-arena-addressed-by-nodeid
[d3.5]: #d35--merging-is-done-explicitly-in-component-code
[d4.3]: #d43--named-style-slots-are-a-components-public-styling-contract
[d4.4]: #d44--interactive-state-is-signals-not-pseudo-classes
[d5.1]: #d51--flexbox-family-via-taffys-low-level-api-over-an-owned-node-tree
[d5.7]: #d57--overflow-hidden-is-the-default-implemented-as-clip-at-paint
[d6.2]: #d62--ordered-layers-not-z-index
[d6.3]: #d63--the-layout-driver-is-two-pass-from-day-one
[d7.1]: #d71--colours-stay-symbolic-until-paint
[d8.1]: #d81--display-width-is-an-agreement-not-a-property-of-a-string
[d8.3]: #d83--the-oracle-is-injected-at-every-width-consuming-site
[d8.4]: #d84--leaf-measurement-takes-available-space-from-day-one
[d8.5]: #d85--the-profile-is-frozen-at-startup-in-v1-with-a-generation-counter-built-now
[d8.6]: #d86--wrapping-char-in-v1-approximate-word-uax-14-in-v2
[d8.7]: #d87--rtl-and-bidirectional-text-are-out-of-scope-for-v1-and-not-foreclosed
[d8.9]: #d89--carried-forward-unverified-items
[d9.1]: #d91--the-animator-sits-between-resolution-and-layout
[d10.1]: #d101--the-styling-layer-is-not-a-separate-compilation-stage
[d10.2]: #d102--a-custom-renderer-rather-than-building-on-ratatui
