# Contributing

## Proposing an ADR

[ADR 001](adrs/001-adr-process.md) defines when an ADR is needed and how it's
written, reviewed and accepted. In short: copy [the template](000-template.md)
to `adrs/NNN-<feature>.md` on a `dev/<feature>` branch, with `<feature>` in
kebab case, and open a PR against `main`.

## Development environment

The tools come from the Nix flake. Enter it with `nix develop`, or let direnv
load it from `.envrc` with `direnv allow`. Entering it puts rumdl and the Nix
formatter in your `PATH` and installs the git pre-commit and commit-msg hooks.

## Checks

The Markdown is formatted and linted with
[rumdl](https://github.com/rvben/rumdl), configured in `.rumdl.toml` (80
columns, paragraphs reflowed). The pre-commit hook runs `rumdl fmt --check` and
`rumdl check` on the staged Markdown files, and `nix flake check` runs both on
every file. To fix the formatting:

```sh
rumdl fmt .
```

Format the flake with `nix fmt`.

## Commit messages

Commits follow TermOxide's convention, `<scope>: <subject>`:

- the scope is required, in lowercase letters, digits, `-` or `/`: `adr` for
  an ADR's content, `docs` for the README and this guide, `build` for the
  flake and the tooling;
- the subject starts with a lowercase letter, in the imperative mood ("add",
  not "added" or "adds"), and ends with a letter or a digit;
- the header is at most 72 characters.

The commit-msg hook rejects a header that breaks these rules. It lets through
the `fixup!`, `squash!` and `amend!` commits that `git rebase --autosquash`
folds away.

The body, when there is one, explains only what the diff doesn't show: why the
change is made. The PR title follows the same convention.
