---
description: "Create a design doc from a refined PM feature spec (Slite or local file)"
argument-hint: "<slite-url-or-id|path> [--project <slug>]"
allowed-tools: ["Read", "Glob", "Grep", "AskUserQuestion",
  "mcp__slite__get-note", "mcp__slite__get-note-children", "mcp__slite__create-note",
  "mcp__atlassian__searchJiraIssuesUsingJql", "mcp__atlassian__getJiraIssue",
  "Bash(gh issue list:*)", "Bash(ls:*)", "Bash(mkdir:*)", "Bash(mv:*)", "Bash(date:*)", "Bash(echo:*)",
  "Edit(~/.local/share/engineer-agent/queue/**)"]
---

# Engineer Agent: Create Design Doc

Generate a structured engineering design doc from a PM's feature spec.

## Arguments

- `$ARGUMENTS` should contain the spec source: a Slite document URL, a bare Slite document ID, or
  a path to a local file
- `$ARGUMENTS` may contain `--project <slug>` to associate with a specific project

```
/engineer-agent create-design-doc https://example.slite.com/p/note/abc123
/engineer-agent create-design-doc docs/specs/checkout-v2.md
/engineer-agent create-design-doc ~/Documents/spec.pdf --project my-api
```

The generated design doc is still published to Slite on approval, whatever the spec's source.

## Steps

### 1. Load the document

Read `${CLAUDE_PLUGIN_ROOT}/references/planning-documents.md` and follow **Document input**
with `$ARGUMENTS`.

### 2. Gather context

Follow **Prior item** in the reference with prior type `spec-refinement`.
Use the refinement Q&A, especially filled-in `_Answer:_` fields.

If `projects.<slug>.slite.design_doc_template` is set (non-empty), fetch that Slite doc via `mcp__slite__get-note` and use its heading structure as the design doc template.

### 3. Create the queue item

Follow **Queue item** in the reference with type `design-doc`, prefix `Design`,
label `Spec` and skill `create-design-doc`.

#### Extra frontmatter

```
spec_refinement_id: "{source_id of completed spec-refinement, if found}"
```

#### Extra metadata

```
**Prior Refinement:** {link to completed refinement or "None"}
```

#### Extra sections

```
{if refinement exists, include:}
### Refinement Q&A
{Q&A content from completed spec-refinement}

```

### 4. Process with Skill

Follow the `create-design-doc` skill behavior to research the codebase and generate the full design doc content in the `## Draft Response` section.

### 5. Report

Report: "Design doc drafted for project '{slug}'. Run `/engineer-agent review-queue` to review."
