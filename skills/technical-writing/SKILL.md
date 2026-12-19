---
name: technical-writing
description: Write or rewrite technical documents (specs, learning spikes, design docs, ADRs, findings, status write-ups) so a reader who was not in the room can follow them. Use when drafting or revising any document meant for other people, in Slite, Confluence, Google Docs, markdown or a PR description. Not for code comments, commit messages or chat replies.
version: 1.0.0
---

# Technical writing

Write so that a capable colleague who missed every meeting, has not read the tickets and does not know the codebase can read the document once, top to bottom, and understand what is being proposed, why, and what is still open.

The target voice is a careful product spec: plain sentences, terms explained where they first appear, one concrete example per abstract idea, and tickets cited as references rather than woven through every line. The failure this skill exists to prevent is the opposite: notes compressed for the author, dense with ticket numbers, cross-references, fragments and unexplained shorthand. Compression saves the writer time and costs every reader more.

## Before writing

1. **Name the reader and what they must do after reading.** Decide, approve, build, review, or just stay informed. Write for that reader. If there are several, write for the least-informed one who still has to act.
2. **Write the conclusion first, in two or three sentences.** If you cannot, you are not ready to write the document.
3. **Keep the template.** If the document follows a team template (Learning Spike, Spec, ADR), keep its headings and order. Improve what is under each heading, not the skeleton. Keep the source's own heading labels too (such as "Q3." or "Option 2"), since readers use them to match an answer to its question.
4. **When rewriting, list every fact in the source first.** Rewriting for clarity must not drop decisions, numbers, owners, dates, risks or open questions. Moving a detail to a references section is fine. Losing it is not.
5. **When rewriting, never invent reasons, owners or names.** If the source lacks something this skill asks for (why a confidence level was chosen, who owns an open item, a person's surname or role), do not supply it. Add it to a short "Gaps to fill" list at the end of the document so the author can fill it in. Plain-language descriptions of teams and systems are fine to add, since they explain rather than claim.

## Structure

- **Open with an overview paragraph in prose.** Say what exists today, what this work changes, and why it matters to the customer or the team. No bullets in the overview.
- **Keep the overview free of formal terms.** Use plain descriptions there ("filters that drop steps a company can't use") and save the formal terms (pre-filters, release toggles, DTS) for the body, where they are defined at first use. An overview that has to define five terms is too dense.
- **Lead every section with its answer.** First sentence or two state the conclusion in plain words. Then the reasoning. Then the evidence. Then what is still open.
- **Introduce the concept before listing its parts.** Before a list of goals or findings, write one or two sentences that explain what the thing is ("A split sends one path into several branches that run at the same time. A join waits for those branches and merges them back."). A list without that framing forces the reader to reverse-engineer it.
- **Group the low-level evidence.** Commit SHAs, file paths, line numbers, PR numbers and exact eval scores go in a short "Evidence" or "References" block at the end of the section, or in an appendix. The body states what the evidence shows.
- **Keep revision history out of the body.** Do not narrate how the document changed ("Reviewed Dec 11, which corrected Q2, Q3…", "~~5–7.5~~ 2.5–5"). State the current position. If the history matters, add a short "Change log" at the end. Superseded estimates and figures go there too.
- **Use tables only for genuinely tabular data** (several items compared on the same attributes). Each cell should be a short phrase or number, not a paragraph. Explain how to read a table in a sentence above it, and state what it shows in a sentence below it.

## Repetition

Compressed documents often say the same thing four times: in a summary, in an answer, in a prototype note and in a recommendation. Each restatement adds length and gives the reader a chance to find two versions that disagree.

- **Say each fact once, in its home section.** Elsewhere, state the conclusion in a sentence and refer to the home section by name ("as the retrieval evals showed") instead of repeating the details.
- **The template wins over this rule.** A template section must stand on its own, even when its answer was worked out elsewhere. Give it a short version of its answer: two to four sentences with the conclusion and the one or two facts that drive it, then point to the full treatment. Never reduce a template section to "see Q5".
- **Fold an author-added summary into the template.** If the source has its own summary section, move its conclusion into the overview and its list of decisions into the recommendation, rather than keeping a third copy.

## Numbers in one place

- **A measurement lives with the experiment that produced it.** That is where its method, caveats and per-case detail go.
- **Headline figures may repeat.** The overview, answers, recommendation and plans may each state the one or two figures that drive their conclusion ("about 10.6k tokens today, which fits in the prompt"; "all 414 operations would be about 145k tokens, which does not"). A reader who reads only the overview or only the recommendation must still see the numbers that justify it. What does not repeat is the evidence behind the figure.
- **An estimate's breakdown lives in one table.** A plan may show the points for each item of work beside that item, since that is where the reader needs them, but the reasoning behind each estimate and its comparison with prototype effort stay in the one table.
- **Do not merge tables across template sections.** When two template sections each have their own table (for example, an estimate breakdown in an answer and a prototype-effort comparison in a Prove section), keep each table where the template puts it. Cut what the two tables duplicate, and give each a one-line summary of what the other shows.
- **Old numbers go to the change log,** not the body.

## Sentences

- **Write full sentences with a subject and a verb.** Not "Cheap to fork. 2 points." but "Forking was cheap: it took one 2-point story."
- **One idea per sentence.** Split sentences that chain facts with semicolons, colons or "plus". Aim for under 25 words; vary length, but never make the reader hold three clauses at once.
- **Use connecting words that show reasoning:** because, so, which means, instead of, rather than, unless, until. The reader should see why one fact leads to the next.
- **Prefer active voice and named actors.** "Main checks the toggles when an automation is saved", not "toggles are checked at save".
- **Use people's full names on first mention, with their team or role** ("Chandler Williams, Orcas"). First names after that. Never initials or "John L". If the source doesn't give a surname or role, use what it gives and list the person under "Gaps to fill".
- **Write out "for example".** Avoid "ie", "e.g.", "w/", "vs" in prose, and arrows (→) as verbs.

## Terms and jargon

- **Define every term the first time it appears, in plain words, in the sentence that uses it.** "DTS (Dynamic Tool Selection), the search Orcas built to choose which tools Ask sees". If a document needs a long glossary, the body is too jargon-heavy.
- **A glossary does not repeat definitions.** If every term is defined inline, drop the glossary. If you keep one as a lookup aid, list each term with a few words and where it is first defined ("DTS: Orcas' tool search. Defined under Context."), not a second full definition.
- **Prefer the plain description over the identifier.** Write "the step record" or "Ask's tool record" and show the code name once in backticks if the reader will need to find it. Do not use code identifiers as nouns throughout the prose.
- **Do not invent internal labels the reader must memorize** (Run A1, F7, Q5, Option D) unless the document uses them as headings the reader can scan to. When you must refer to one, add a few words of meaning: "Run E, which added all of Main's public operations".
- **Spell out metrics and say which direction is good.** "MRR (mean reciprocal rank), which is 1.0 when the right step always ranks first".

## Numbers and evidence

- **Interpret every number.** Say what it means for the decision before or after giving it. Not "k=5: 37, 42, 43" but "Adding the filters moved five more cases into the top five results. Changing the search text moved one more. So the filters, not the text, made the difference."
- **Give the comparison, not just the value.** Against what baseline, threshold or estimate?
- **State confidence and its reason in words.** "Medium confidence: the main eval has not run yet, and one person wrote all the test cases." When rewriting and the source gives only a level, keep the level and list the missing reason under "Gaps to fill"; if every level lacks a reason, list that once.
- **Mark provenance.** Say where a claim comes from (a meeting, a person, a measurement) when the reader may weigh it. Mark your own examples and inferences: "This example is ours, not from a source." "This is inference, not yet confirmed with the owner."

## Tickets and links

- **Cite tickets at the section level** when one ticket backs the whole section: next to the heading or in an Evidence line.
- **Cite inline when claims rest on different tickets.** If each bullet or sentence is backed by its own ticket, a short reference at the end of that sentence ("…in the top 10 ([AIA-1375](…))") keeps the link between claim and source. Moving them all to an Evidence line would lose which ticket supports which claim. Keep it to one reference per sentence, and describe the work in words rather than letting the ticket key stand in for it.
- **Link a ticket the first time it appears,** with its title or a few words of meaning. A bare "AIA-1375" tells the reader nothing. If the source mentions a ticket without a link, build the link from the tracker URL pattern the document already uses; the fact check should not count these as additions.
- **Cross-references pair the heading label with its name.** When headings carry labels the reader can scan for (Q3, Option 2), refer to them as "Q3 (OpenAPI attributes)" or "as Q5 (release pipeline) explains": the label lets the reader find the heading, and the name tells them what it is without looking. Never a bare "see Q3" or "(Q5)". When headings have no labels, use the name alone ("see the release pipeline answer"). Use at most one cross-reference per paragraph; if a paragraph needs more, it is leaning on other sections instead of making its own point. Reference sections (Change log, Gaps to fill, Evidence lines, References) are exempt: they exist to point at other sections, so list as many labels as an entry needs ("Dec 11: corrected Q1 (effort), Q2 (closed beta tools) and Q3 (OpenAPI attributes)").

## Examples and scenarios

- **Give at least one concrete example for every abstract rule or finding.** Use a real customer process where possible ("a promotion above a threshold goes to Finance and the department head at the same time").
- **Use short narrative scenarios** for use cases and risks: a bold lead-in naming the situation, then three or four sentences telling what happens.

## Open questions and decisions

- **Say plainly what is not decided.** "What 'satisfied' means for a join — all branches, any branch or a set number — is not yet decided."
- **Every open item names an owner and, if known, a date.** Phrase it as the question the owner must answer.
- **Separate decisions needed from information still being gathered.**

## Fact check (rewrites)

After a rewrite, check it against the source mechanically, not by rereading:

- Every URL, ticket key, PR number and commit SHA in the source appears in the rewrite. Script this (for example, extract them with a regex from both files and diff the sets).
- Spot-check numbers, dates and owners: pick every figure in the source's decision-bearing sections and confirm each one appears with the same meaning.
- List anything you could not place, and anything you added that the source does not say, so the author can confirm it.

## Publishing to Slite

- Large documents go up in several calls: create the note with the first part, then append the rest in order.
- **Send dividers as `<separator />`, not `---`.** Write `---` in the markdown file if you like, but convert every one to `<separator />` before sending. A chunk that starts with `---` is read as frontmatter, and Slite silently drops everything up to the next `---`.
- **Pipe tables become Slite tables.** In a cell, a line break followed by `- ` gets its first dash escaped to `\-`; it still displays as a dash. Avoid lists in cells where you can.
- Escape literal `<`, `>` and `&` in text as entities; leave inline code and URLs alone.
- After publishing, read the note back and confirm every heading is present, in order.

## Before publishing, check

- [ ] Could someone outside the team explain the conclusion after one read?
- [ ] Does every section start with its answer?
- [ ] Is every term, acronym and metric defined where first used?
- [ ] Is every number interpreted?
- [ ] Are there sentence fragments, stacked parentheticals or semicolon chains? Rewrite them.
- [ ] Are tickets cited at section level, or once per sentence where claims rest on different tickets?
- [ ] Does any evidence appear in full in more than one place? (Headline figures may repeat; their method and detail may not.)
- [ ] Does every template section stand on its own, without being only a pointer?
- [ ] Are cross-references written as label plus name ("Q3 (OpenAPI attributes)"), never a bare label, at most one per paragraph?
- [ ] Is revision history out of the body?
- [ ] When rewriting: did the mechanical fact check pass?
- [ ] When rewriting: did you invent no reasons, owners or names, and list each gap under "Gaps to fill"?
- [ ] Are the source's heading labels (Q1, Option 2) still in the headings?

See `examples.md` for before-and-after rewrites.
