---
feature: adr-process
start-date: 2026-12-02
status: draft # draft | accepted | rejected | deferred | superseded by NNN
author: ciznia
related-issues: https://github.com/TermOxide/ADRs/pull/1
---

# ADR process

## Summary

Architecture decisions are proposed as Markdown documents in this repository,
TermOxide/ADRs, written from `000-template.md` and reviewed as a pull request
before the work they describe starts. An ADR is accepted once all members
approve the PR and it's merged; after that it only changes through a new ADR
that supersedes it. The process is adapted from NixOS's [RFC
0001][nix-rfc-0001].

## Motivation

Some changes are big enough that the entire team should agree on them before
anyone writes the code: they add a concept to the framework, change what an app
author writes, or are hard to undo once released. Settling those in a document
first saves implementation work that would be thrown away, and leaves a record
of why the framework looks the way it does.

There are two ADRs so far, both in the framework repository: the styling one
(`adr/style/`, TermOxide/TermOxide#177, 48 decisions), and the hot-reload one
(`adr/hot_reload/`, merged in TermOxide/TermOxide#196, 57 decisions), which
copied the styling one's format. That format was never written down, so it only
exists by copying the last record. Each record lands as one PR, too big to
review meaningfully: the styling one has been open since August, while the style
implementation stack (TermOxide/TermOxide#220 onwards) is built on decisions
that were never accepted. This ADR writes down one format and one path from idea
to accepted decision.

## Detailed design

### When an ADR is needed

An ADR is needed for a substantial change, which includes:

- a change to what an app author writes: the `App` trait, the macros, signals,
  the view tree;
- a new or removed concept or crate in the framework, or a public API change in
  a `termoxide-*` crate that breaks existing apps;
- a change to a format that crosses a boundary: the hot-reload wire schema, a
  persisted state trace, the CLI's commands and flags;
- a new dependency that shapes the architecture (a runtime, a renderer backend);
- a change to this process.

An ADR is not needed for bug fixes, internal refactors, documentation, tests,
dependency bumps, or a public API addition that changes nothing existing. Those
go through the usual issue and PR workflow. A PR making a substantial change
without an accepted ADR can be closed until one is.

When in doubt, ask the team on the issue before writing either.

### Writing and reviewing an ADR

1. Copy `000-template.md` to `adrs/NNN-<feature>.md`, `NNN` being the next free
   number and `<feature>` a kebab-case ident, on a `dev/<feature>` branch, and
   fill it in with `status: draft`. Leave the template's comments out.
2. Open a PR against `main` and link it in `related-issues`. If another ADR took
   the number in the meantime, the later one renumbers before merging.
3. Every member of the team reviews it, and it needs all their approvals.
4. Iterate on the PR until everyone approves. Prototypes are welcome as
   evidence, and their results belong in Alternatives; they are not the
   implementation.
5. Merge it with its final status:
   - `accepted`: the team agrees on the design. It can be implemented, but
     acceptance doesn't guarantee every implementation PR gets merged as is.
   - `rejected`: no agreement could be reached, or the team decided against it.
     There is no committee to break a tie, so a contested ADR is rejected by
     default. The Summary starts with a short reason. Rejected ADRs keep their
     number and stay in the repository, so the reasoning isn't lost.
   - `deferred`: agreed on in principle, but not to be built now. A later PR
     moves it to `accepted`.

### After an ADR is accepted

- Implementation is tracked as issues in the repository it lands in, under an
  epic when it spans several stories, and listed in `related-issues` as they're
  created, followed by the implementation PRs. Implementation PRs link back to
  the ADR.
- A merged ADR is not edited apart from its metadata and fixes that don't change
  meaning (typos, links). Changing a decision takes a new ADR; when it's
  accepted, the old one's status becomes `superseded by NNN`.
- If implementation shows the design doesn't hold, the implementation stops and
  a new ADR is written, rather than the code quietly diverging from the record.

### Format

- One Markdown file per ADR, readable on GitHub without a checkout, with a
  single top-level title. Diagrams are Mermaid or ASCII, so they render there
  too.
- The Detailed design states what the framework must do; the Alternatives say
  why. There is no separate spec document next to the ADR.
- An ADR holds one decision and the choices it's made of. If the Detailed design
  needs more than a handful of sections that could each be reviewed on their
  own, it should be split into several ADRs.

## Examples and Interactions

A way to swap the renderer backend by feature flag is proposed as
`002-renderer-backend.md` and accepted through the steps above. A year later, a
second backend design replaces it: `0NN-renderer-backend-v2.md` is accepted, and
the same PR sets `002`'s status to `superseded by 0NN`.

This ADR is itself the first one written this way: `001`, merged once the team
approves.

The styling and hot-reload records move here as they are, then get converted;
see Future work.

## Drawbacks

- It adds a step before substantial work starts. The process exists to help
  changes land, not as a goal of its own; if it ends up slowing the team more
  than it saves, it should be revised by an ADR.
- Writing the reasoning up front is more work than recording it after the fact,
  especially when the answer is only found by prototyping.
- Plain Markdown is less pleasant to navigate than the current records' pages
  for a large design.
- A decision and its implementation live in two repositories, so they're linked
  by hand.

## Alternatives

### Keep the current method (rejected)

The styling and hot-reload records are each a folder of hand-written HTML pages
with their own CSS and script: an index, one page per domain, and numbered
decisions (`D1.1` …), 48 and 57 of them, each with a status (accepted, deferred,
reserved, unverified), the alternatives considered, the reasoning, and the
consequences. A separate `SPEC.md` restates the requirements without the
reasoning.

What it did well: per-decision IDs that code and other documents can cite,
explicit rejected alternatives, and statuses finer than accepted/rejected. The
template keeps the alternatives and the reasoning, and the Format section keeps
decisions small enough to cite by ADR number instead.

Rejected because:

- **There's no acceptance step.** Nothing says when a record is accepted, so
  implementation goes ahead without it: the style stack is built on
  TermOxide/TermOxide#177 while it is still unmerged.
- **It's too big to review.** 48 or 57 decisions in one PR can't get a real
  review; separate ADRs can.
- **HTML is hard to review and read.** A diff of HTML markup hides the wording
  change in it, and GitHub shows the source instead of the page.
- **The spec and the record drift.** The same decisions written twice, in
  `SPEC.md` and in the pages, have to be kept in sync by hand.
- **There's no template.** The format is whatever the previous record did,
  copied with its styling.
- **They weren't numbered**, so the order they were made in isn't kept.

### Keep ADRs in the framework repository

That's where the current records are, under `adr/`. A repository of their own
gives ADRs their own history and review, without going through the framework's
CI and release flow from `dev/trunk` to `main`, and lets a decision cover more
than the framework's code.

### One short ADR per decision (Nygard / MADR)

Short records of context, decision, and consequences, one per decision. They're
cheap to write, but they have no room for motivation, prior art or examples, and
a design like hot reload would have become dozens of files that only make sense
read together. The Format section gets the small size without losing the
context.

### No process: issues and PR discussions only

Decisions end up spread over threads, hard to find later, with nothing marking
which one is final.

### NixOS's later process with shepherds and a steering committee

A committee nominating a shepherd team for every RFC suits a project of NixOS's
size, not a team whose every member reviews every ADR. The template drops those
fields.

### Numbering ADRs by their PR number, as NixOS does

It avoids renumbering, but leaves gaps in the sequence and doesn't tell readers
the order decisions were made in. With few ADRs open at once, collisions are
rare enough to renumber by hand.

## Prior art

- [NixOS RFC 0001][nix-rfc-0001]: the base for this process. It gives the same
  split between substantial changes and the normal PR workflow, and rejection by
  default when there is no consensus. Its co-author role is dropped here, since
  the whole team reviews every ADR. It moves rejected RFCs to a separate folder,
  which this ADR doesn't, to keep their numbers stable.
- [Python PEP 1][pep-1], which RFC 0001 points to as a stricter alternative,
  with a full status lifecycle and dedicated editors. Its superseded status is
  reused here.
- [Rust RFCs][rust-rfcs], the model for NixOS's template sections, including
  Prior art and Unresolved questions.
- [Michael Nygard's ADRs][nygard] and [MADR][madr], see Alternatives.

## Unresolved questions

- Does the process strike the right balance between formality and speed for a
  team this size?
- Should decisions inside an ADR keep citable IDs, like the hot-reload record's
  `D1.1`?

## Future work

- Convert `adr/hot_reload/`, backported here from TermOxide, and its `SPEC.md`
  to this format, as a single ADR (TermOxide/ADRs#2).
- Move the styling record (TermOxide/TermOxide#177) here, then convert it the
  same way.
- Add an ADR link to TermOxide's PR template for implementation PRs.
- Check the front matter of the ADRs in CI.

[nix-rfc-0001]: https://github.com/NixOS/rfcs/blob/master/rfcs/0001-rfc-process.md
[pep-1]: https://peps.python.org/pep-0001/
[rust-rfcs]: https://github.com/rust-lang/rfcs
[nygard]: https://cognitect.com/blog/2011/11/15/documenting-architecture-decisions
[madr]: https://adr.github.io/madr/
