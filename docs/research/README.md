# Research

Durable findings from [research tickets](../agents/issue-tracker.md#research-tickets).
Each document is a [record](../../WAY_OF_WORKING.md#terms): it states what
was found when it was written and is not rewritten to current guidance. A
later investigation writes a new document that links the earlier one.

## Layout

One folder per investigation, named `NNNN-<slug>` with the ticket's issue
number, such as `0004-backup-engine-evaluation/`:

- `README.md`: the findings, in the format below.
- `scripts/`: the experiment scripts, runnable from the repository root.
- `fixtures/`: small, generated or hand-written test data. Large or
  generated data is produced by a script into a gitignored directory, never
  committed.

## Format

Each findings document has these sections, in this order:

1. **Question**: what is investigated, and the ticket.
2. **Sources**: documentation and source files consulted, linked at a
   pinned version or revision where possible.
3. **Assumptions**.
4. **Method**: the experiments, how to run them, on which machine, macOS
   version and tool versions.
5. **Results**: what was observed. Mark each claim **Verified** (an
   experiment here showed it), **Documented** (a source says so, not yet
   verified) or **Unverified** (believed, without a source).
6. **Limitations**: what the experiments could not show.
7. **Open questions**.
8. **Implications**: for Svalbard's architecture and scope.
9. **Next steps**: recommended issues or ADRs. Triage files them.

## Safety

Experiments follow the [Safety rules](../../AGENTS.md#safety-rules): they
create their own disposable repositories and data, under a temporary or
gitignored directory, and refuse to run against anything else. A script
that needs a cloud account, a NAS share or credentials takes them from the
environment, never from a file in the repository, and states what it
creates and what it costs before it runs.
