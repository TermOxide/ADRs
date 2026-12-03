---
feature: (unique kebab-case ident, e.g. hot-reload; the file is adrs/NNN-<feature>.md)
start-date: (today's date, YYYY-MM-DD)
status: draft # draft | accepted | rejected | deferred | superseded by NNN
author: (GitHub handle of the main author)
related-issues: (this PR, the TermOxide epic or issues, then the implementation PRs, as full links)
---

# (Title of the decision)

## Summary

<!-- One paragraph explanation of the decision. -->

## Motivation

<!-- Why are we doing this? What does it let an app author do that they
     can't today, or what does it fix in the framework? What is the
     expected outcome? -->

## Detailed design

<!-- The core, normative part of the ADR: what the framework must do,
     not why (that goes in Alternatives).
     Explain it in enough detail for someone who knows the codebase to
     implement it, down to the specifics and corner cases, but stay terse.
     Name the `termoxide-*` crates it touches and any change to their
     public API, and say whether it breaks existing apps. -->

## Examples and Interactions

<!-- Illustrates the detailed design: app-side code using it, and how it
     interacts with the rest of the framework (reactivity, layout and
     styling, rendering, events, hot reload).
     If the detailed design feels rudely short, make this section longer. -->

## Drawbacks

<!-- What are the disadvantages of doing this? Cost for app authors,
     maintenance, build times, binary size, performance. -->

## Alternatives

<!-- What other designs were considered? What is the impact of not doing
     this? For each design decision, discuss the alternatives and why the
     chosen one is better. The reader should come out convinced it's the
     best solution for the problem at hand. -->

## Prior art

<!-- How do other projects solve this? Other TUI frameworks (ratatui,
     Textual, Bubble Tea, Ink...), reactive UI frameworks (SolidJS,
     Leptos, Dioxus...), or anything else relevant. Summarize what was
     good or bad and compare it to this proposal. -->

## Unresolved questions

<!-- What parts of the design are still TBD or unknown? An ADR can be
     accepted with some left open, if they don't block implementation. -->

## Future work

<!-- What future work would this imply or impact, without being part of
     it? Link the issues for it once they exist. -->
