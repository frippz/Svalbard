# Skills

The skills in this folder, how they load, where they come from and how they
are maintained. When to use them is in
[Agent skills](../../AGENTS.md#agent-skills).

Claude Code reads them through the `.claude/skills` symlink. A reference to
the "Skill tool" means loading the named skill; to run a skill, follow its
`SKILL.md`.

The repo carries a skill only when its workflow invokes it, a skill it
carries calls it, or maintaining the repo's own skills and agent
instructions needs it. General development tools, such as prototyping,
debugging or session handoffs, are each developer's own.

All skills here are ours: the repo changes them like any other file. They
were copied from the developer's FrontPac Intelligence and Headroom
projects, which took them from
[livingit-intelligence](https://github.com/LivingIT/livingit-intelligence);
the provenance below is theirs.

## Written here

- `pr-description`: the pull request body template.
- `work-ticket`: works one ticket from pick to pull request. Here it also
  works research tickets, as
  [Research tickets](../../docs/agents/issue-tracker.md#research-tickets)
  defines them.

## Adapted from mattpocock/skills

Taken from https://github.com/mattpocock/skills, including supporting
files. License: MIT, full notice in
[LICENSE-mattpocock](LICENSE-mattpocock).

Last compared at revision `b0618bc436ad893b3c5e84e55fba86586d34a404`:

- Building and reviewing: `tdd`, `code-review`, and `codebase-design`,
  which `tdd` calls. `tdd` and `codebase-design` have Swift examples, from
  Headroom. `code-review` looks for the spec only in the developer's input
  and the issues its commits and pull request reference. It adds a third
  axis, Bugs, whose findings a fresh verifier sub-agent confirms or drops;
  tags every finding Important, Nit or Pre-existing; and can review only a
  merge's conflict resolution and skip findings an earlier round reported.
- Maintaining skills and agent instructions: `writing-for-agents`.
- Issue intake and specs: `triage`, `grilling`, which `triage` calls,
  `to-spec` and `to-tickets`. `triage`, `to-spec` and `to-tickets` carry
  this repo's rules directly: its label names, its contract and its search
  before publishing. `to-tickets` also closes the spec it splits. `triage`
  is the single intake, which also takes an idea in free text.

Last compared at revision `d81f3a183412e71a5b1e84ca21bc1a35eea03a60`:

- `domain-modeling`: in intake it captures terms and ADR text in the
  conversation, every ADR has a status, and an existing ADR changes only in
  its status, a status note or a repointed link.

Other upstream skills, such as `prototype`, `diagnosing-bugs` and
`research`, are not carried: research tickets follow the
[research format](../../docs/research/README.md) instead. A personal
mattpocock-skills plugin shows its own copies with a `mattpocock-skills:`
prefix; this repo's skills are the unprefixed ones.

## Maintenance

Upstream is a source of ideas, not of updates. When upstream changes a skill
we adapted, review the change and take what we want, in part or not at all,
like any other edit. Record the revision a skill was last compared against
here.
