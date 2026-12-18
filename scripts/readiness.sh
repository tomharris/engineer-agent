#!/bin/bash
set -eu
jq -Rsc --arg repo "$1" --arg trust "$2" '
  def field($key):
    [split("\n")[] | select(startswith($key + ":")) | sub("^[^:]+:\\s*";"") | sub("\\s+$";"")]
    | if length == 1 then .[0] else "" end;
  def verdict($decision;$why): {decision:$decision,rationale:$why,verification:"Review scope and request a verification plan"};
  if $trust != "trusted" then verdict("manual";"Trusted assessment unavailable")
  else
    field("Verification") as $test |
    (if field("Repository")=="" or field("Scope")=="" then verdict("clarify";"Missing or conflicting scope")
     elif field("Scope")=="multiple" or field("Scope")=="oversized" then verdict("split";"Multiple changes required")
     elif field("Repository")!=$repo then verdict("manual";"Review repository ownership")
     elif field("Dependencies")!="ready" then verdict("blocked";"Dependency readiness unconfirmed")
     elif field("Scope")!="single" or ([field("Acceptance"),$test] | any(test("^(|tbd|unknown|n/a|todo|[?])$";"i")))
       then verdict("clarify";"Clarify acceptance, scope or verification")
     else verdict("implement";"Single repository with acceptance and verification") end)
    | if $test!="" then .verification=$test else . end
  end'
