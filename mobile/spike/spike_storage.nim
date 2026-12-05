## spike_storage.nim: §5 step 2 of the mobile plan through storage_module's typed calls. Its
## own file, since storage's and delivery's calls each define the `lcn.metrics_source` types.

{.push raises: [], gcsafe.}

import std/[monotimes, os, times]
import ./[spike_common, spike_docs]
import ./gen/storage_module_calls

const
  RoundTripBytes = 1 shl 20 ## 1 MiB
  ChunkBytes = 256 * 1024

proc failureText(f: StorageFailure): string =
  result = $f.code.kind
  if f.detail.isSome:
    result.add " (" & f.detail.get & ")"

proc storageRoute*(set: RouteSet): Result[RouteHandle, string] =
  set.routeTo(storageDoc, [fetchDoc, metricsDoc])

proc storageRoundTrip*(h: RouteHandle): Result[string, string] =
  ## Puts 1 MiB through upload_init, upload_chunk and upload_finalize, reads it back
  ## through download_init (local) and download_chunk, and compares the bytes.
  var data = newSeq[byte](RoundTripBytes)
  var x = 0x2545F491'u32 # xorshift32: the same bytes every run
  for i in 0 ..< data.len:
    x = x xor (x shl 13)
    x = x xor (x shr 17)
    x = x xor (x shl 5)
    data[i] = byte(x and 0xff)
  let t0 = getMonoTime()
  let init = h.invoke(StorageUploadInitRequest(filename: Opt.some("m22-spike.bin"))).valueOr:
    return err("upload_init: " & describe(error))
  if init.kind != StorageUploadInitResponseKind.Map_session:
    return err("upload_init: " & failureText(init.arm_Map_failure.failure))
  let session = init.arm_Map_session.session
  var off = 0
  while off < data.len:
    let n = min(ChunkBytes, data.len - off)
    let r = h.invoke(StorageUploadChunkRequest(session: session, data: data[off ..< off + n])).valueOr:
      return err("upload_chunk at " & $off & ": " & describe(error))
    if r.kind != StorageUploadChunkResponseKind.Map_bytes:
      return err("upload_chunk at " & $off & ": " & failureText(r.arm_Map_failure.failure))
    off += n
  let fin = h.invoke(StorageUploadFinalizeRequest(session: session)).valueOr:
    return err("upload_finalize: " & describe(error))
  if fin.kind != StorageUploadFinalizeResponseKind.Map_cid_locator:
    return err("upload_finalize: " & failureText(fin.arm_Map_failure.failure))
  let cid = fin.arm_Map_cid_locator.cid
  let dl = h.invoke(StorageDownloadInitRequest(cid: cid, local: Opt.some(true))).valueOr:
    return err("download_init: " & describe(error))
  if dl.kind != StorageDownloadInitResponseKind.Map_session_size:
    return err("download_init: " & failureText(dl.arm_Map_failure.failure))
  let dsession = dl.arm_Map_session_size.session
  var back: seq[byte]
  for _ in 0 ..< 4096:
    let c = h.invoke(
      StorageDownloadChunkRequest(session: dsession, max: Opt.some(uint32(ChunkBytes)))
    ).valueOr:
      return err("download_chunk at " & $back.len & ": " & describe(error))
    if c.kind != StorageDownloadChunkResponseKind.Map_data_eof:
      return err("download_chunk at " & $back.len & ": " & failureText(c.arm_Map_failure.failure))
    back.add c.arm_Map_data_eof.data
    if c.arm_Map_data_eof.eof:
      break
  let ms = (getMonoTime() - t0).inMilliseconds
  if back != data:
    return err(
      "read back " & $back.len & " bytes, put " & $data.len & ": the bytes differ (cid " & cid & ")"
    )
  ok(
    "put " & $data.len & " bytes as cid " & cid & " (size " & $dl.arm_Map_session_size.size &
      "), read back " & $back.len & " equal bytes in " & $ms & " ms"
  )

# §5 step 8 (C2): an object on the second node only, fetched over the network. -----------------

proc storageConnect*(h: RouteHandle, peerId, address: string): Result[string, string] =
  ## Dials the second node's storage (TCP and Noise: storage's only transport).
  let t0 = getMonoTime()
  let r = h.invoke(
    StorageConnectRequest(peer_id: peerId, addrs: Opt.some(@[address]))
  ).valueOr:
    return err("connect: " & describe(error))
  if r.kind != StorageConnectResponseKind.Map:
    return err("connect: " & failureText(r.arm_Map_failure.failure))
  ok("connected to " & peerId & " at " & address & " in " & $(getMonoTime() - t0).inMilliseconds & " ms")

proc storageFetch*(h: RouteHandle, cid: string): Result[string, string] =
  ## Starts the background download of `cid` into this node's store; answers the download id,
  ## then how often it asked. The manifest is looked up through the DHT, where the peer's
  ## provider record arrives in its own time, so `not_found` is asked again every 250 ms for
  ## up to 60 s (storage's own test_module_fetch retries its stat the same way).
  let t0 = getMonoTime()
  var asked = 0
  while true:
    inc asked
    let r = h.invoke(StorageFetchRequest(cid: cid)).valueOr:
      return err("fetch: " & describe(error))
    let tries =
      " (asked " & $asked & " times over " & $(getMonoTime() - t0).inMilliseconds & " ms)"
    if r.kind == StorageFetchResponseKind.Map_download_id:
      return ok($r.arm_Map_download_id.download_id & tries)
    let f = r.arm_Map_failure.failure
    if f.code.kind != StorageFailureCodeKind.Not_found or
        getMonoTime() - t0 > initDuration(seconds = 60):
      return err("fetch: " & failureText(f) & tries)
    sleep(250)

proc fetchStatus(
    h: RouteHandle, cid: string, id: uint64
): Result[(uint64, uint64, bool), string] =
  let r = h.invoke(StorageFetchStatusRequest(cid: cid, download_id: id)).valueOr:
    return err("fetch_status: " & describe(error))
  if r.kind != StorageFetchStatusResponseKind.Map_blocks_done_blocks_total_done:
    return err("fetch_status: " & failureText(r.arm_Map_failure.failure))
  let s = r.arm_Map_blocks_done_blocks_total_done
  ok((s.blocks_done, s.blocks_total, s.done))

proc storageFetchStatus*(h: RouteHandle, cid: string, id: uint64): Result[string, string] =
  let (blocksDone, total, done) = ?h.fetchStatus(cid, id)
  ok("blocks " & $blocksDone & " of " & $total & (if done: ", done" else: ", in flight"))

proc storageFetched*(
    h: RouteHandle, cid: string, id: uint64, path: string
): Result[string, string] =
  ## Waits (up to 300 s) for the download to finish, then reads the object from this node's
  ## own store (`local`) and compares it with `path`, the file the second node uploaded.
  let t0 = getMonoTime()
  var last = (0'u64, 0'u64, false)
  for _ in 0 ..< 1500:
    last = ?h.fetchStatus(cid, id)
    if last[2]:
      break
    sleep(200)
  if not last[2]:
    return err("the download did not finish in 300 s: blocks " & $last[0] & " of " & $last[1])
  let waited = (getMonoTime() - t0).inMilliseconds
  var expected: seq[byte]
  try:
    let s = readFile(path)
    expected = @(s.toOpenArrayByte(0, s.high))
  except IOError as e:
    return err("cannot read " & path & ": " & e.msg)
  let dl = h.invoke(StorageDownloadInitRequest(cid: cid, local: Opt.some(true))).valueOr:
    return err("download_init: " & describe(error))
  if dl.kind != StorageDownloadInitResponseKind.Map_session_size:
    return err("download_init: " & failureText(dl.arm_Map_failure.failure))
  let session = dl.arm_Map_session_size.session
  var back: seq[byte]
  for _ in 0 ..< 65536:
    let c = h.invoke(
      StorageDownloadChunkRequest(session: session, max: Opt.some(uint32(1 shl 20)))
    ).valueOr:
      return err("download_chunk at " & $back.len & ": " & describe(error))
    if c.kind != StorageDownloadChunkResponseKind.Map_data_eof:
      return err("download_chunk at " & $back.len & ": " & failureText(c.arm_Map_failure.failure))
    back.add c.arm_Map_data_eof.data
    if c.arm_Map_data_eof.eof:
      break
  if back != expected:
    return err(
      "read back " & $back.len & " bytes, the second node uploaded " & $expected.len &
        ": the bytes differ"
    )
  ok(
    "the download finished (blocks " & $last[0] & " of " & $last[1] & ") " & $waited &
      " ms after this step began; read " & $back.len &
      " bytes from this node's store, equal to the second node's file"
  )
