## spike_docs.nim: the contract documents of the desktop spike's modules (mobile plan M2.2),
## as their packages ship them, embedded by the build (`-d:spike…Cddl=PATH`).

const
  spikeStorageCddl {.strdefine.} = ""
  spikeDeliveryCddl {.strdefine.} = ""
  spikeRlnCddl {.strdefine.} = ""
  spikeOpenmetricsCddl {.strdefine.} = ""
  spikeFetchCddl {.strdefine.} = ""
  spikeMetricsCddl {.strdefine.} = ""

  storageDoc* = staticRead(spikeStorageCddl)
  deliveryDoc* = staticRead(spikeDeliveryCddl)
  rlnDoc* = staticRead(spikeRlnCddl)
  openmetricsDoc* = staticRead(spikeOpenmetricsCddl)
  fetchDoc* = staticRead(spikeFetchCddl)
  metricsDoc* = staticRead(spikeMetricsCddl)
