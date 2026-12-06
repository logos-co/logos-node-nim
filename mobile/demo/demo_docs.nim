## demo_docs.nim: contract documents embedded by the build (`-d:demo...Cddl=PATH`, mobile plan M2.7).

const
  demoStorageCddl {.strdefine.} = ""
  demoDeliveryCddl {.strdefine.} = ""
  demoRlnCddl {.strdefine.} = ""
  demoOpenmetricsCddl {.strdefine.} = ""
  demoFetchCddl {.strdefine.} = ""
  demoMetricsCddl {.strdefine.} = ""

  storageDoc* = staticRead(demoStorageCddl)
  deliveryDoc* = staticRead(demoDeliveryCddl)
  rlnDoc* = staticRead(demoRlnCddl)
  openmetricsDoc* = staticRead(demoOpenmetricsCddl)
  fetchDoc* = staticRead(demoFetchCddl)
  metricsDoc* = staticRead(demoMetricsCddl)
