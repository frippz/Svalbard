# Writing Agent Briefs

An agent brief is an issue's body, written when the issue moves to `ready-for-agent`: the body of a new issue filed for an idea, or an existing issue's body replaced in full. A changed brief replaces the body again. It is the authoritative specification that an agent will work from. The body it replaces and the discussion are context: the agent brief is the [contract](../../../docs/agents/issue-tracker.md#contract). Carry what the brief needs from them in your own words, as [Contract](../../../docs/agents/issue-tracker.md#contract) says.

## Principles

### Durability over precision

The issue may sit in `ready-for-agent` for days or weeks. The codebase will change in the meantime. Write the brief so it stays useful even as files are renamed, moved, or refactored.

- **Do** describe interfaces, types, and behavioral contracts
- **Do** name specific types, function signatures, or config shapes that the agent should look for or modify
- **Don't** reference file paths: they go stale
- **Don't** reference line numbers
- **Don't** assume the current implementation structure will remain the same

### Behavioral, not procedural

Describe **what** the system should do, not **how** to implement it. The agent will explore the codebase fresh and make its own implementation decisions.

- **Good:** "The `SkillConfig` type should accept an optional `schedule` field of type `CronExpression`"
- **Bad:** "Open src/types/skill.ts and add a schedule field on line 42"
- **Good:** "When a user runs `/triage` with no arguments, they should see a summary of issues needing attention"
- **Bad:** "Add a switch statement in the main handler function"

### Complete acceptance criteria

The agent needs to know when it's done. Every agent brief must have concrete, testable acceptance criteria. Each criterion should be independently verifiable.

- **Good:** "Running `gh issue list --label needs-triage` returns issues that have been through initial classification"
- **Bad:** "Triage should work correctly"

### Explicit scope boundaries

State what is out of scope. This prevents the agent from gold-plating or making assumptions about adjacent features.

## Template

```markdown
## Agent Brief

**Kind:** bug / enhancement / research
**Summary:** one-line description of what needs to happen

**Current behavior:**
Describe what happens now. For bugs, this is the broken behavior.
For enhancements, this is the status quo the feature builds on.

**Desired behavior:**
Describe what should happen after the agent's work is complete.
Be specific about edge cases and error conditions.

**Key interfaces:**
- `TypeName`: what needs to change and why
- `functionName()` return type: what it currently returns vs what it should return
- Config shape: any new configuration options needed

**Acceptance criteria:**
- [ ] Specific, testable criterion 1
- [ ] Specific, testable criterion 2
- [ ] Specific, testable criterion 3

**Test seams:**
As [Contract](../../../docs/agents/issue-tracker.md#contract) defines them.
- A public interface (a view, a type's public API, a script's output): the behaviour a test observes there
- Or, instead of entries: No automated test: <reason>

**Out of scope:**
- Thing that should NOT be changed or addressed in this issue
- Adjacent feature that might seem related but is separate
```

## Research briefs

A [research ticket](../../../docs/agents/issue-tracker.md#research-tickets) uses the same template, with **Kind:** research and these fields in place of Current behavior, Desired behavior and Key interfaces:

- **Question:** what the research must answer, and why Svalbard needs to know.
- **Context:** the scope, ADRs, research documents and issues it builds on, as links.
- **Proposed experiment:** what to try, on what disposable data, and what to measure. Leave the method's details to the agent.
- **Deliverables:** the findings document in `docs/research/`, its scripts and fixtures, and any proposed ADR.

Its acceptance criteria name questions answered and experiments run, never a conclusion. Its test seams say `No automated test: research`. An experiment that needs approval is a separate `ready-for-human` ticket, as the research tickets section says.

## Examples

### Good agent brief (bug)

```markdown
## Agent Brief

**Kind:** bug
**Summary:** Skill description truncation drops mid-word, producing broken output

**Current behavior:**
When a skill description exceeds 1024 characters, it is truncated at exactly
1024 characters regardless of word boundaries. This produces descriptions
that end mid-word (e.g. "Use when the user wants to confi").

**Desired behavior:**
Truncation should break at the last word boundary before 1024 characters
and append "..." to indicate truncation.

**Key interfaces:**
- The `SkillMetadata` type's `description` field: no type change needed,
  but the validation/processing logic that populates it needs to respect
  word boundaries
- Any function that reads SKILL.md frontmatter and extracts the description

**Acceptance criteria:**
- [ ] Descriptions under 1024 chars are unchanged
- [ ] Descriptions over 1024 chars are truncated at the last word boundary
      before 1024 chars
- [ ] Truncated descriptions end with "..."
- [ ] The total length including "..." does not exceed 1024 chars

**Test seams:**
- The function that reads SKILL.md frontmatter: the description it returns
  for inputs under, at and over 1024 characters

**Out of scope:**
- Changing the 1024 char limit itself
- Multi-line description support
```

### Bad agent brief

```markdown
## Agent Brief

**Summary:** Fix the triage bug

**What to do:**
The triage thing is broken. Look at the main file and fix it.
The function around line 150 has the issue.

**Files to change:**
- Sources/Svalbard/Triage.swift (line 150)
- Sources/Svalbard/Types.swift (line 42)
```

This is bad because:
- No kind
- Vague description ("the triage thing is broken")
- References file paths and line numbers that will go stale
- No acceptance criteria
- No test seams
- No scope boundaries
- No description of current vs desired behavior
