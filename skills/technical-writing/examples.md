# Before and after

Each "before" is real compressed writing. Each "after" keeps every fact.

## Fragments and stacked references

**Before**

> **Cheap to fork.** 2 points. The unneeded modules (organisms, L3 qualification, publish and sync, model publishing, public OpenAPI download) are about 1.7k of 6k source lines plus deploy config. The list is on AIA-1368.

**After**

> Forking was cheaper than we estimated. Copying the service and getting its tests passing took one 2-point story. About 1,700 of its 6,000 lines of source code are features workflows don't need, such as Ask's organisms and its own publishing jobs, and those can be removed in a later cleanup. The full list is on [AIA-1368](…).

## Numbers without meaning

**Before**

> At k=5, Ask's `flat_concat` text scored 37 of 46 without pre-filters (Run A) and 42 with them (A1). The step document scored 43 (B).

**After**

> The filters mattered more than the search text. We counted how often the right step appeared in the top five results, across 46 test requests. Ask's existing search text found it 37 times. Adding three filters before ranking — only available steps, only steps the company has turned on, and only the newest version of each — raised that to 42. Switching to a search text written for workflow steps added one more, to 43, which is within noise.

## Jargon used before it is defined

**Before**

> Option D, F4–F9: the events design and requirements in the AIA-127 design doc. F4: search about 1,000 events by meaning. F7: only topics Main's consumer reads.

**After**

> The catalog design doc ([AIA-127](…)) already sets out how events join the catalog: teams that own an event add an automations section to its schema in the registry, and the registry's checks validate it. That design expects about 1,000 events eventually, so they need to be searched by meaning rather than listed. It also excludes deprecated events and events Main does not listen to.

## Short answer that is still shorthand

**Before**

> **Short answer:** flow control isn't a catalog entry. Human steps come from Main's descriptors. Workflow-only steps stay out of Ask because Ask's catalog never holds them, so tag filtering isn't needed.

**After**

> Not everything a workflow does belongs in the catalog. Flow control, such as "wait" or "if this, then that", is part of the workflow language itself, so Main keeps describing it as it does today. Approval and Task steps have no API behind them, so their only definition is Main's step descriptor files, and the catalog reads them from there. Because workflow-only steps live in a catalog Ask never reads, Ask cannot pick them by mistake. That removes the need for the tag filtering we planned earlier.

## Revision history in the body

**Before**

> *First pass Dec 10, from Slite, Jira, Slack and the repos. Reviewed Dec 11 against main 3009b78, ask-orchestrator 1da3d66 and Jira, which corrected Q2 (step counts), Q3 (descriptor fields), Q6 and Q1's staffing assumption.*

**After** (in the body)

> These answers come from the Dec 9 meetings, the linked tickets, and the code as of Dec 11. Where an answer rests on inference rather than something we checked, it says so.

**After** (in a Change log at the end)

> - Dec 11: checked against the code and Jira; corrected step counts, descriptor fields, how the fork reads events, and the staffing assumption.

## A good model (from a product spec)

> A logic step does the calculating so conditions have the right values to route on. It reads values already in the run, works out new ones, and writes them to the variable store. A condition then reads those values and decides where the run goes next. The logic step does the work; the condition routes.
>
> For example, a compensation change carries current pay, proposed pay, and the job's pay band. No field holds "this raise is 14%", so a condition has nothing to check. A logic step calculates the percent increase, and a condition then sends the change to Finance if the increase is over 10%.

What makes it work: the concept is defined before anything else, each sentence holds one idea, the example is concrete and plausible, and there is not one ticket number in the paragraph.
