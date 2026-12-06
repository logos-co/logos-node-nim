## demo_openmetrics.nim: openmetrics_module client step for mobile plan M2.7 (§5 step 5).

{.push raises: [], gcsafe.}

import ./[demo_common, demo_docs]
import ./gen/openmetrics_module_calls

proc openmetricsRoute*(set: RouteSet): Result[RouteHandle, string] =
  set.routeTo(openmetricsDoc, [])

proc openmetricsInfo*(h: RouteHandle): Result[string, string] =
  ## "<running> <host> <port> <targets>".
  let r = h.invoke(OpenmetricsGetInfoRequest()).valueOr:
    return err("get_info: " & describe(error))
  var names = ""
  for t in r.targets:
    if names.len > 0:
      names.add ","
    names.add t.name
  ok($r.running & " " & r.listen_host & " " & $r.port & " " & names)
