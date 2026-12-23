---
description: "Analyze a PM feature spec (Slite or local file) and draft clarifying questions"
model: sonnet
argument-hint: "<slite-url-or-id|path> [--project <slug>]"
allowed-tools: ["Read", "Glob", "Grep", "AskUserQuestion",
  "mcp__slite__get-note", "mcp__slite__get-note-children",
  "mcp__atlassian__searchJiraIssuesUsingJql", "mcp__atlassian__getJiraIssue",
  "Bash(gh issue list:*)", "Bash(ls:*)", "Bash(mkdir:*)", "Bash(mv:*)", "Bash(date:*)", "Bash(echo:*)",
  "Edit(~/.local/share/engineer-agent/queue/**)"]
---

# Engineer Agent: Refine Spec

Analyze a PM's feature spec and draft structured clarifying questions.

## Arguments

- `$ARGUMENTS` should contain the spec source: a Slite document URL, a bare Slite document ID, or
  a path to a local file
- `$ARGUMENTS` may contain `--project <slug>` to associate with a specific project

```
/engineer-agent refine-spec https://example.slite.com/p/note/abc123
/engineer-agent refine-spec docs/specs/checkout-v2.md
/engineer-agent refine-spec ~/Documents/spec.pdf --project my-api
```

## Steps

### 1. Load the document

Read `${CLAUDE_PLUGIN_ROOT}/references/planning-documents.md` and follow **Document input**
with `$ARGUMENTS`.

### 2. Create the queue item

Follow **Queue item** in the reference with type `spec-refinement`, prefix `Refine`,
label `Spec` and skill `refine-spec`.

### 3. Process with Skill

Follow the `refine-spec` skill behavior to analyze the spec and fill in the `## Draft Response` section with clarifying questions, suggested changes, feasibility notes, and related tickets.

### 4. Report

Report: "Spec refinement drafted for project '{slug}'. Run `/engineer-agent review-queue` to review."
