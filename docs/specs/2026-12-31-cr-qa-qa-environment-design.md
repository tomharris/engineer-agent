# cr-qa: a QA environment that adapts to the scripts authors write

## Intent

The cr-qa job reviews a teammate's pull request when they ask for it in Slack. Then it runs the QA
scripts attached to the Jira ticket. Most QA runs that go wrong today fail because the environment,
not the pull request, is wrong. A ticket author writes a script for the stack on their own laptop,
with their own data and settings. cr-qa runs it somewhere else: a container with no database, or a
fresh database with no company in it. The script stops before it tests anything, and the request
ends as "QA could not run". A person then has to read the logs, change the setup by hand and ask
for the request to be run again.

We do not control how authors write their scripts, and we cannot ask them to follow a format. So
the environment has to adapt to the scripts, not the other way round. This design does that in
three ways. First, the default environment looks like a developer's laptop: a database with a
company in it and the usual environment variables set, so most scripts just
work. Second, bash reads each script and its output for signs of what it needs, using patterns
kept in a local file, and sets that up and runs the script again once. Third, failures nobody
recognized are collected so the maintainer can teach the job a new pattern, and a broken or fixed
environment never needs a person to rerun requests by hand.

The person who must act on this document is the plugin's maintainer, who approves the phases. The
decisions at the end are already made. Each project's environment (the seed data, settings and patterns) is built in local adapter files, not in this repository.

## What went wrong in December

Seven cr-qa requests between December 1 and December 11 ended badly. One ended badly because of the
pull request, and six because of the job or its environment. The job's own faults (Slack timeouts,
duplicate reviews, lost comments, requests that could not be retried) were fixed in
[PR #287](https://github.com/tomharris/engineer-agent/pull/287). What remains is the environment.
Every environmental failure was a script needing something the runner did not give it, and finding
out only by failing.

The table lists each case with what the script needed, what the runner gave it, and which part of
this design would have handled it. The last column is our inference from the scripts and logs, not
a tested result.

| Request | Script needed | Runner gave it | Outcome | Handled by |
|---|---|---|---|---|
| A | a database with migrations applied | the unit-test image, with no database | QA failed (exit 255) | reading the script |
| B | a database | the unit-test image, with no database | QA failed, twice | reading the script |
| C | a company in the local database, `TEST_COMPANY_ID` | a fresh, empty database | could not run | default environment |
| D | the `BETA_REPORTS` setting turned on | a fresh database with default settings | could not run | reading the script |
| E | a company with an owner and a regular user, `APP_HOST` | an empty database, and no `APP_HOST` | could not run | default environment |
| F | `TEST_COMPANY_HOST` | a minimal environment without it | could not run | reading the script |

None of these QA failures came from a defect in the pull request. (Requests B and F also had
review findings, which stopped them on their own.) A teammate later ran the scripts for requests A
and C on a seeded stack, and they passed 6 of 6 and 7 of 7 checks. None of the six authors
declared what their script needed, and none should have to.

Three things made these failures expensive:

- **A model guessed the runner.** The QA plan run reads the script and picks a runner by its
  description. For request A it picked the runner with no database.
- **A model decided the script "could not run".** The QA verify run reads the logs of a failed
  script and decides whether it stopped before testing anything. That decision gives no
  machine-readable reason, so nothing could act on it.
- **"Could not run" was final.** Fixing the environment did nothing for the requests that had
  already failed. Someone had to rerun each one by hand.

Evidence: `state/jobs.log` and the job's ledger `state/jobs/<project>.cr-qa.requests.tsv` for
December 1 to 11, the tickets' comments, and the project's stack runner adapter. The requests are
labelled A to F here, and the variable and setting names are illustrative, because the tickets and
adapter are internal.

## Goals

- Scripts written for a developer's laptop run their checks without the author changing anything.
- Bash, not a model, picks the runner, from what it can see in the script.
- A need the job recognizes, in the script or in its output, gets set up, and the script runs
  again once.
- A need the job does not recognize ends with a comment that says what the script printed and what
  the environment offers, and is collected so the maintainer can teach the job about it.
- A broken runner never ends a request. Fixing a runner brings back the requests it could not run.

## Non-goals

- Asking authors to write their scripts differently. The design may accept an optional hint (see
  part 7), but nothing depends on it.
- Writing any project's seed data, settings or patterns into this repository. They live in the local
  adapter files for each project, as the security reviewer does today.
- QA plans written as prose with no script. cr-qa checks those criteria against the code today,
  and this design does not change that.
- Changing how review findings, approval or the Jira transition work.

## Anti-goals (failure even if it "works")

- Editing an author's script so that it runs. A script that hardcodes a value from the author's
  laptop, such as a company ID that does not exist here, is reported, never rewritten. A rewritten
  script tests something the author did not write.
- Text from a script, its output or the pull request becoming a command, a path, or an environment
  variable name that config did not list. Script text and output are only ever compared against
  lists that config and adapter files declare.
- A recognized or guessed "missing need" getting the pull request approved. A rerun only gives the
  script another chance to produce results. Without results, QA could not run, which never
  approves.
- Repairing in a loop. A script gets at most one rerun after a repair, in a single job run.
- Secrets in what the environment exports to a script. Runners export fixture data such as a
  company ID or a host name. Credentials stay out, as they do today under `env -i` (an empty
  environment that only listed variables are added to).

## Design

The design has seven parts. They are ordered by how many December failures each handles, and each
works without the parts after it.

### 1. A default environment that looks like a developer's laptop

The cheapest way to adapt to scripts we don't control is to give them what their authors had. Most
December scripts assumed the same things: a running database, one company with a few users in it,
sometimes a setting turned on, and a handful of environment variables naming that company and its host.

Each runner gains an optional `prepare` command. Bash runs it before every script on that runner,
while holding the runner's lock. For the main application, the stack runner's `prepare` seeds a standard
company fixture (a company with an owner and a regular user), turns on only the settings the
script needs (part 2), and prints the variables it exports as `NAME=value` lines. Bash keeps a line only
when the runner's config lists that name under `exports` and the value has no newline. It adds
those variables to the script's otherwise empty environment.

The fixture exports each value under every name authors have used for it. For example, the company
ID goes out as both `TEST_COMPANY_ID` and `COMPANY_ID`, and the host as `APP_HOST` and
`TEST_COMPANY_HOST`. A new alias is one line in the adapter.

For example, the scripts for requests C and E would have found their company, users and
`APP_HOST` already in place, and run their checks instead of stopping at their preflight.

### 2. Bash reads the script for signs of what it needs

Some needs decide which runner to use, and authors never say them. The script shows them, though.
A script that loads the application's bootstrap file or opens a database connection needs the stack. A script that
reads `getenv('TEST_COMPANY_HOST')` needs that variable. A script that names `BETA_REPORTS`
probably needs that setting.

Bash reads each downloaded script against a list of patterns, kept in a local adapter file. Each
pattern maps text in the script to a requirement. A requirement is a kind and, for some kinds, a
name:

- `db`: a live database the script can read and write.
- `app`: the full application bootstrap, for example a PHP app's `bootstrap.php`.
- `fixture:<name>`: a named set of seed data, such as `fixture:company`.
- `setting:<NAME>`: a feature setting turned on for the fixture company.
- `env:<NAME>`: an environment variable the script reads.

A pattern can capture a name, for example the variable in `getenv('…')`. The captured name is
never used as found. Bash compares it with the names the runners list, and drops it if no runner
lists it.

Each runner lists, under `provides`, the requirements it can meet. Bash picks the first runner, in
config order, that provides every requirement found. Config order is the preference, so the
maintainer lists cheap runners first. A script with no signs at all runs on the first runner, and
part 3 moves it to a richer one if its output shows it needed one. The plan run no longer picks the
runner.

For example, request A's script loads the bootstrap and runs migrations, which a pattern maps to
`db`. The unit-test runner provides nothing, so bash picks the stack. Request D's script names
`BETA_REPORTS`. The stack lists that setting, so bash passes `setting:BETA_REPORTS` to
`prepare`, which turns it on before the script runs.

### 3. Bash recognizes how scripts fail, repairs, and reruns once

A script that is missing something tends to fail in one of a few recognizable ways: a refused
database connection, an unset variable, a "company not found" from its own preflight. The same
adapter file holds output patterns, each mapping a known failure message to a requirement. For
example, `SQLSTATE\[HY000\] \[2002\]` maps to `db`, and a PHP warning about an undefined
`APP_HOST` maps to `env:APP_HOST`.

When a script fails, bash reads the end of its output against these patterns. Then:

- **If a runner can provide every recognized requirement,** bash runs that runner's `prepare` with
  the requirements added, and reruns the script once. The runner may be a richer one than the
  first. For example, a script that failed on the unit-test runner with a refused connection moves
  to the stack.
- **If no runner can,** the request ends "QA could not run". The comment names each requirement
  and says that no runner provides it.
- **If nothing is recognized,** the script's failure goes to the verify run as today, which may
  still use part 4.
- **If the rerun fails again,** its result stands. A recognized failure after the repair means QA
  could not run. Any other failure is a real QA failure.

The output is untrusted, because the script runs the pull request's code. That is why a recognized
requirement only selects from what config already allows. A pull request that fakes a database
error only causes one rerun of its own QA.

### 4. A model may name a missing need, but only from the list

Some failures won't match any pattern, especially early on. The verify run already reads the
failed script's output and decides whether it stopped before testing anything. It gains one more
field: a list of missing requirements, each chosen from the union of every runner's `provides`,
which bash puts in the prompt. Bash discards any entry not exactly on that list, then handles the
rest as in part 3, with the same single rerun.

This follows the rule the plugin uses for every model judgment: a model can only narrow a set that
config produced. A wrong guess costs one rerun. It can never approve, because the rerun still has
to produce passing results.

### 5. Unrecognized failures teach the job new patterns

Patterns only cover failures someone has seen. So every "QA could not run" that no pattern
explained is kept with its evidence (the output, run spec and verdict, which PR #287 already
saves), and grouped by the last error line of its output. A new `jobs-ctl.sh qa-gaps <job>`
command lists the groups, with counts and the tickets in each. The first time a new group appears,
the job sends one ntfy notification.

The maintainer turns a group into a pattern, a fixture change, or an alias, in the adapter files.
Part 6 then brings back the requests that group stopped. For example, if three scripts in a week
fail with "Call to undefined method …Fixtures::forTesting()", the maintainer can see that they all
expect a test helper the fixture doesn't load, and add it once.

### 6. A broken runner delays a request, and a fixed runner brings it back

**Health checks.** Each runner may have a `health` command, a quick check that it works at all.
Bash runs it before claiming a request, with a short timeout. If the runner a script needs is
unhealthy, or its `prepare` fails, the request takes the `retry` outcome added in PR #287. It is
picked up again after 30 minutes, for up to 3 runs, and none of this counts toward the job's
automatic pause. A failed health check also pushes one ntfy notification per outage, not one per
run.

For example, if Docker is not running, the stack's health check fails. A request that needs `db`
waits instead of ending, and the maintainer gets one notification that the stack is down.

**Environment fingerprints.** When QA could not run, the ledger row records a fingerprint of the
environment: a hash of each runner's config entry and its `command`, `prepare` and `health`
files, plus the pattern file. On each job run, bash computes the current fingerprint. A "could not
run" request whose fingerprint differs becomes due again once, if it was posted within the last 7
days and has only the job's own claim reaction. So adding a pattern or fixing the fixture brings
back the requests it would have helped, and each gets a new verdict.

### 7. Help for authors, never a requirement

Authors who want certainty can name what their script needs in a comment near its top, for example
`// qa-requires: db, setting:BETA_REPORTS`. Bash adds those entries to what it found in
part 2. A script without the comment loses nothing.

Every "QA could not run" comment ends with a short description of the environment: the runners,
the fixture company and its users, the settings that are on, and the variables set. This is
written by bash from config. An author who reads it can see what their script can rely on next
time. The QA scripts that pr-pipeline publishes to tickets (`qa-<KEY>.sh`) carry the hint comment,
written by bash from what the pipeline's own QA used.

## Config

New, all optional, under each `qa.script_runners.<name>`:

- `provides`: the requirements the runner can meet, for example `[db, app, "fixture:company",
  "setting:BETA_REPORTS", "env:APP_HOST"]`. Missing means it provides nothing.
- `exports`: the variable names `prepare` may export.
- `prepare`: absolute or `~/` path. Runs under the runner's lock, with a timeout of `qa.timeout`.
  Gets the requirements as arguments, each already matched against `provides`.
- `health`: absolute or `~/` path. Runs before the claim, with a 60-second timeout.

New, optional, under `qa`:

- `patterns`: absolute or `~/` path to the pattern file. Each line has a source (`script` or
  `output`), an extended regular expression, and the requirement it maps to, which may use the
  first captured group as its name.

Validation (`jobs_validate_cr_qa`) rejects relative paths, unknown keys, malformed requirements and
patterns that do not compile, as it does for `command` today. A runner with `prepare` must have a
non-empty `provides`.

The settings a runner lists are concrete names, not a wildcard. The adapter can generate that list
from the application's own table of settings.

## Outcomes and receipts

No new outcomes. "QA could not run" (`qa-not-run`) gains a reason that bash wrote, such as "needs
fixture:billing, which no runner provides", or the unrecognized last error line. A runner that is
down maps to the existing `retry`. Ledger rows for `qa-not-run` gain an eighth column, the
environment fingerprint. Rows without it are treated as having no fingerprint, so they are never
requeued automatically. The run's evidence records which runner ran each script, what bash
recognized, and whether it reran.

## Invariants touched

- **Untrusted text is only the left side of a comparison.** Script text, script output, captured
  names, the verify run's missing list and `prepare` output are matched against `provides` and
  `exports`. They never choose a command, path or variable name that config did not list.
- **Judgments only narrow config-derived sets.** The model's missing list is filtered to the
  runners' `provides`.
- **Could-not-run never approves.** Failed setup and a recognized failure after the rerun both lead
  to "could not run".
- **Only bash executes scripts.** `prepare` and `health` are config commands that bash runs, like
  the runner `command` today.
- **The runner lock covers setup.** `prepare` runs under the same lock as the script, so
  pr-pipeline's QA server cannot re-point the stack in between.

## Phases

1. **The default environment (plugin and local adapter).** Part 1: the `prepare` and `exports`
   hooks in the plugin, and a `prepare` adapter for the main application's stack runner that seeds the company
   fixture from a script, turns on the settings it is given and exports the variables with their aliases. This alone
   would have let requests C and E run their checks.
2. **Reading scripts and output (plugin and local adapter).** Parts 2 and 3: the pattern file,
   runner choice by bash, and the one repair-and-rerun. With phase 1, this would have handled all
   six December failures.
3. **Health checks and fingerprints (plugin).** Part 6.
4. **The model's missing list and the gaps report (plugin).** Parts 4 and 5.
5. **Help for authors.** Part 7. This can start any time after phase 2.

Success is measured from the ledger and `state/cr-qa/` evidence. The share of QA runs that end
"could not run", or that a person reruns by hand, should fall after each phase. After phase 4, every
"could not run" should have a bash-written reason: either a need no runner provides, a group in
the gaps report, or a runner the maintainer must fix.

## Builder's discretion

- Where the pattern matcher and runner choice live (`lib-cr-qa.sh` is the likely home).
- How much of the script's output bash reads for output patterns.
- The exact comment wording, as long as it names each unmet requirement.
- How the gaps report groups failures, as long as one group's members share a cause.
- Whether `health` results are cached briefly across job runs.

## Decisions

The maintainer made these decisions on December 31, 2026.

- **The company fixture is built by a seed script.** It creates the company and its users from
  scratch on the fresh database, so it is deterministic, reviewable and follows the schema. A
  sanitized database snapshot was the alternative: quicker to set up, but it drifts from the schema.
- **The fixture turns on only the settings a script needs.** A setting is on when part 2 found it in
  the script, part 3 or part 4 named it, or the author's hint listed it. This matches production
  more closely than turning every setting on, which tests a company no customer has and can hide
  defects that only appear with a setting off.
- **A script with no signs starts on the cheapest runner and moves up.** It runs on the first runner
  in config order, and a recognized failure moves it to a richer one for its single rerun. Starting
  on the richest runner would cost the stack's lock and start-up time on every request.
- **Fingerprint requeues are automatic.** A "could not run" request whose environment fingerprint
  changed becomes due again without asking, within the 7-day window. The new verdict is judged
  against the pull request's current head, as any rerun is.

## Gaps to fill

- The exact contents of the company fixture: which users, roles and data the December scripts
  assumed beyond "an owner and a regular user".
- How the seed script finds a setting by name in the application's table of settings.
- The variable names authors have used for the company ID, host and users, for the alias list.
- The first set of patterns, taken from the December scripts and their output.
- Whether other projects' runners, such as a Python one, need a fixture as well, or only
  environment variables.
