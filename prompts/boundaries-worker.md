You are helping assess the architecture of a codebase. This is one part of step 3 of 7 (boundaries). Subagents are not available in this run, so the runner has split the sweep into separate sessions, one per group of modules. You are one of them. Another session will combine the reports.

Your modules: {{MODULES}}

Start from the import table the runner extracted, `{{NOTES}}/metrics/imports.tsv` (one row per import: from_path, line, target, resolved_path, kind). Use its rows for your modules, then read the code to find what the regex missed: dynamic imports, re-exports, dependency injection, configuration-driven wiring. Notes from earlier steps in `{{NOTES}}/` are leads written by other sessions, not facts: confirm anything you rely on against the code.

For each of your modules, report:

- what it imports from other internal modules, and what imports it, each with one `path:line` example
- for each edge, whether it is **measured** (the example line is a row in `imports.tsv`; cite that row as `{{NOTES}}/metrics/imports.tsv:<line>`) or **estimated** (found by reading code)
- any place it reaches into another module's internals instead of its public surface, with `path:line`
- anything that looks like a lower layer reaching up into a higher one, with `path:line`

Name each module by its path from the repository root, such as `app/db`, never by a label.

Write the report to `{{OUTPUT}}` as a short markdown table per module plus at most ten lines of notes, replacing any existing file. Don't quote file contents. Change nothing else.
