# Coordinated development proposal

A product issue in api may belong entirely to web. Hand that off through
existing routing, with one target and one claim. Use coordination only when
both repositories require changes. Ambiguous scope goes to human triage.
No live dispatcher is enabled by this proposal.

## Admission

1. Record a trusted plan with parent issue and cycle, producer and consumer
   repositories, bases, contract, acceptance checks and maximum spend per
   child. Require explicit human approval of that plan digest. A changed plan
   needs fresh approval. Denial or missing approval leaves the issue untouched.
2. Reserve one parent attempt and fenced generation. Write claim intent once.
   The parent alone may claim or release. Children have unique keys by parent
   attempt and repository. Before each action recheck live parent ownership,
   the target's trusted authors, command and push allowlists, autonomy tiers
   and branch capacity. Restrict each worker to its own checkout and credentials.
3. Reserve each call against its child allocation, shared workflow ceiling,
   target project day and global day atomically. Keep unresolved charges
   reserved. Wait when capacity or funds run out.

## Verification and recovery

Open the producer draft first. Export a versioned contract artifact with
digest and full producer head. Build the consumer against that artifact.
Require passing child CI, path policies and a combined integration run
keyed by both full heads, artifact digest and policy version. Re-read both
open PRs before requesting human review. Merge order is a human decision.

On restart acquire a new generation after expiry, reconcile the claim and
each child by remote identity and branch, and reuse existing drafts. Ambiguous
writes require investigation. With only the producer complete, resume the
consumer. Any producer push invalidates the contract binding and pair result.
Rebuild the artifact and retest the consumer. A consumer push invalidates
pair verification. A closed child freezes both until a human confirms merge,
reopening or abandonment and resolves the parent. Never auto-merge.

Run `bash tests/coordinated.test.sh` to simulate these decisions from fixture
overrides on an approved pair. The simulation assumes live permissions and
budget admission have succeeded. It performs no tracker operations.
