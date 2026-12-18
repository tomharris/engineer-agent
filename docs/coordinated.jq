def full: type == "string" and test("^[0-9a-f]{40}$");
def next_step:
  if .required == ["web"] then "handoff"
  elif .required != ["api","web"] or .closed then "human recovery"
  elif .approved != true then "await approval"
  elif (.producer | full | not) then "implement producer"
  elif (.consumer | full | not) then "implement consumer"
  elif .built_against != .producer then "recheck consumer contract"
  elif .verified != [.producer,.consumer] then "verify pair"
  else "human review" end;

. as [$overrides, $expected] |
"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" as $api |
"cccccccccccccccccccccccccccccccccccccccc" as $web |
{required:["api","web"], approved:true, closed:false, producer:$api,
 consumer:$web, built_against:$api, verified:[$api,$web]} + $overrides | next_step
