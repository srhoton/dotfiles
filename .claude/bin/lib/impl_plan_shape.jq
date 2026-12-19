# impl_plan_shape.jq: the shape check the jq-based impl-plan helpers share.
#
# Run it as `jq -r -f lib/impl_plan_shape.jq PLAN.json`. It prints one problem per line and
# nothing for a plan that has the shape those helpers rely on: any output means "exit 2".
# It is not the full schema (impl-plan-status owns that); it covers the fields the selection,
# the table and the edits read: a top-level object with steps[] and phases[] arrays, unique
# string step ids, dependsOn ids that name a step, and the shapes of tickets, phase, title and
# repos.
#
# Users: impl-plan-next, impl-plan-show, impl-plan-set (tests: bin/tests/impl-plan-next.sh,
# bin/tests/impl-plan-tools.sh).
if type != "object" then "top level must be an object"
elif (.steps | type) != "array" then "steps must be an array"
elif (.phases | type) != "array" then "phases must be an array"
elif any(.phases[]; type != "object") then "every phases[] entry must be an object"
else
  ( [.steps | to_entries[] | select((.value | type) != "object" or (.value.id | type) != "string")
     | "steps[\(.key)] must be an object with a string id"][]?),
  ( if all(.steps[]; type == "object" and (.id | type) == "string") then
      ( ([.steps[].id] | group_by(.) | map(select(length > 1) | .[0])[] | "duplicate step id \(.)"),
        ( (.steps | map({key: .id, value: true}) | from_entries) as $known
          | .steps[] | .id as $sid
          | (.dependsOn // []) as $deps
          | if ($deps | type) != "array" then "step \($sid): dependsOn must be an array"
            else ($deps[] | select(type != "string" or ($known[.] | not))
                  | "step \($sid): unknown dependsOn id \(tojson)") end ),
        # field shapes the selection and the table rely on
        ( .steps[] | .id as $sid
          | ( if ((.tickets // []) | (type == "array" and all(.[]; type == "string"))) then empty
              else "step \($sid): tickets must be an array of strings" end ),
            ( if ((.phase // "") | type) == "string" then empty
              else "step \($sid): phase must be a string" end ),
            ( if ((.title // "") | type) == "string" then empty
              else "step \($sid): title must be a string" end ),
            ( (.repos // []) as $r
              | if ($r | type) != "array" then "step \($sid): repos must be an array of objects"
                else ( $r | to_entries[]
                       | if (.value | type) != "object" or (.value.name | type) != "string"
                         then "step \($sid): repos[\(.key)] must be an object with a string name"
                         elif ((.value.exists // false) | type) != "boolean"
                         then "step \($sid): repos[\(.key)].exists must be a boolean"
                         else empty end ) end ) )
      )
    else empty end )
end
