---
description: "Break a design doc (Slite or local file) into phased implementation tickets"
model: sonnet
argument-hint: "<slite-url-or-id|path> [--project <slug>]"
allowed-tools: ["Read", "Glob", "Grep", "AskUserQuestion",
  "mcp__slite__get-note", "mcp__slite__get-note-children",
  "mcp__atlassian__searchJiraIssuesUsingJql", "mcp__atlassian__getJiraIssue",
  "Bash(gh issue list:*)", "Bash(ls:*)", "Bash(mkdir:*)", "Bash(mv:*)", "Bash(date:*)", "Bash(echo:*)",
  "Edit(~/.local/share/engineer-agent/queue/**)"]
---

# Engineer Agent: Create Tickets

Break a design doc into phased implementation tickets with dependencies.

## Arguments

- `$ARGUMENTS` should contain the design doc source: a Slite document URL, a bare Slite document
  ID, or a path to a local file
- `$ARGUMENTS` may contain `--project <slug>` to associate with a specific project

```
/engineer-agent create-tickets https://example.slite.com/p/note/abc123
/engineer-agent create-tickets docs/design/checkout-v2.md
/engineer-agent create-tickets ~/Documents/design.pdf --project my-api
```

## Steps

### 1. Load the document

Read `${CLAUDE_PLUGIN_ROOT}/references/planning-documents.md` and follow **Document input**
with `$ARGUMENTS`.

### 2. Gather context

Follow **Prior item** in the reference with prior type `design-doc`.
Include any additional detail from the completed design doc.

If `projects.<slug>.jira.project` is set, search Jira for existing tickets related to this feature area using `mcp__atlassian__searchJiraIssuesUsingJql`. Use keywords from the design doc title to find potential duplicates or related work.

### 3. Create the queue item

Follow **Queue item** in the reference with type `ticket-plan`, prefix `Tickets`,
label `Design Doc` and skill `create-tickets`.

#### Extra frontmatter

```
design_doc_id: "{source_id}"
jira_project: "{projects.<slug>.jira.project}"
```

#### Extra metadata

```
**Prior Design Doc in Queue:** {link to completed design-doc or "None"}
**Jira Project:** {jira_project or "Not configured"}
```

#### Extra sections

```
{if completed design-doc queue item exists, include:}
### Queue Design Doc Context
{Draft Response content from completed design-doc}

{if existing Jira tickets found, include:}
### Existing Related Tickets
{list of related Jira tickets with keys and titles}

```

### 4. Process with Skill

Follow the `create-tickets` skill behavior to research the codebase and generate the phased ticket breakdown in the `## Draft Response` section.

### 5. Report

Count the number of tickets and phases generated in the draft response.

Report: "Ticket plan drafted for project '{slug}': {N} tickets across {M} phases. Run `/engineer-agent review-queue` to review."
