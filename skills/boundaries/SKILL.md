---
name: boundaries
description: Step 3 of 7 in the architecture interrogation. Uses subagents to map module boundaries, dependency direction, cycles, and layer violations.
disable-model-invocation: true
---

You are assessing the architecture of a codebase. This is step 3 of 7: map boundaries and dependencies. You are in a fresh session, so start by reading `.interrogate/01-orient.md` and `.interrogate/02-patterns.md`. If either is missing, stop and tell the user which step to run first.

## Task

Map which modules depend on which, and whether the direction of those dependencies matches the layering the patterns notes describe.

The runner has already extracted imports at the assessed commit: `.interrogate/metrics/imports.tsv` has one row per import statement in Python, JavaScript/TypeScript, Go, Java, and Kotlin, with its `path:line`, the resolved file or package, and whether it is internal, external, or unresolved. `fanin.tsv` aggregates it. Use these as the baseline edge table. Your job is to check and complete it, not to rebuild it.

This is a wide sweep, so delegate it. Start one subagent per top-level package or module (use the list in the orient notes; group very small ones). Ask each subagent to report, for its package only:

- whether the package's rows in `imports.tsv` are right: spot-check a few, and list any `unresolved` rows it can resolve and any imports the regex missed (dynamic imports, path aliases, re-exports, languages it doesn't cover), each with `path:line` and marked estimated
- which other internal packages it imports, with one `path:line` example per edge
- which external systems it talks to directly
- what it exports that other packages use
- anything that looks like a reach across a boundary, such as importing another module's internals

Tell each subagent to return a short table and no file contents. Then combine the reports yourself:

- **Dependency table**: one row per edge (from, to, example location), marking each edge measured (from `imports.tsv`) or estimated (found by a subagent).
- **Cycles**: every import cycle, with the edges that form it.
- **Direction violations**: every place a lower layer reaches into a higher one, or a module bypasses another's public surface.
- **Shared kernel**: packages nearly everything depends on.

Spot-check at least three of the edges the subagents report by reading the cited line yourself, starting with estimated ones. The runner checks every measured edge against `imports.tsv` itself, so your reading is best spent on what it can't check.

## Rules

- Every number is either **measured** or **estimated**. A measured number cites the row it came from in `.interrogate/metrics/` (for example `.interrogate/metrics/churn.tsv:12`); those files are produced by the runner at the assessed commit, and you must not edit them. An estimated number says how you estimated it. If the metrics directory doesn't exist (an interactive session, or a target with no git history), every number is estimated: say so.
- Change nothing except files under `.interrogate/`.
- Every edge and violation cites `path:line`.
- Name each module by its path from the repository root, such as `app/db`, never by a label such as "the data layer". Spell a module the same way everywhere it appears. Choose modules that don't nest: if `app` and `app/db` are both modules, imports map to the innermost one.
- An edge is **measured** only when its example line is a row in `imports.tsv`. An edge you found by reading code the regex missed is **estimated**.
- If the code contradicts earlier notes, say so in your notes. Don't edit the earlier files.

## Output

Write the findings to `.interrogate/03-boundaries.md`, replacing any existing file. Use the four headings above, then **Open questions**.

End the file with these three findings indexes, exactly in this form. The runner checks them against `imports.tsv`: it stops the run if a measured edge's line isn't an import from `from` into `to`, if any cited line imports something other than what the row claims, or if a cycle uses an edge that is neither measured nor in the edge table. It reports measured edges and cycles you left out.

One row per edge in the dependency table. `example` is one `path:line` inside `from`; `measured` is `yes` or `no`:

```
<!-- findings-index: edges -->
| from | to | example | measured |
| :- | :- | :- | :- |
| app/api | app/db | app/api/users.py:12 | yes |
```

One row per cycle, listing the modules in order and returning to the first. If there are none, write one row with `none`:

```
<!-- findings-index: cycles -->
| modules |
| :- |
| app/api -> app/db -> app/api |
```

One row per direction violation. `location` is the `path:line` of the reach, inside `from`; `kind` is `layer` (a lower layer reaching a higher one) or `internals` (bypassing a module's public surface). If there are none, keep the header and separator lines with no rows beneath them. The same goes for the edge table when no module imports another.

```
<!-- findings-index: violations -->
| from | to | location | kind |
| :- | :- | :- | :- |
| app/db | app/api | app/db/hooks.py:4 | layer |
```

Then reply with a summary of at most ten lines, and tell the user the next step: run `/clear`, then `/interrogate:trace <feature>`.
