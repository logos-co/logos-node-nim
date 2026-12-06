## demo_storage.nim: storage_module client steps for mobile plan M2.7 (§5 steps 2, 6, 8).
## Separate file because storage_module and delivery_module calls both define lcn.metrics_source.

{.push raises: [], gcsafe.}

import std/[monotimes, os, strutils, times]
import ./[demo_common, demo_docs]
import ./gen/storage_module_calls

const
  RoundTripBytes* = 1 shl 20 ## 1 MiB (§5 step 2 & step 6 kill/background persistence)
  ChunkBytes = 256 * 1024
  DefaultSeed* = 0x2545F491'u32

proc failureText(f: StorageFailure): string =
  result = $f.code.kind
  if f.detail.isSome:
    result.add " (" & f.detail.get & ")"

proc nextByte(x: var uint32): byte {.inline.} =
  x = x xor (x shl 13)
  x = x xor (x shr 17)
  x = x xor (x shl 5)
  byte(x and 0xff)

proc makePayload(n: int, seed: uint32): seq[byte] =
  result = newSeq[byte](n)
  var x = seed
  for i in 0 ..< n:
    result[i] = nextByte(x)

proc storageRoute*(set: RouteSet): Result[RouteHandle, string] =
  set.routeTo(storageDoc, [fetchDoc, metricsDoc])

proc putBytes(h: RouteHandle, filename: string, data: openArray[byte]): Result[string, string] =
  let init = h.invoke(StorageUploadInitRequest(filename: Opt.some(filename))).valueOr:
    return err("upload_init: " & describe(error))
  if init.kind != StorageUploadInitResponseKind.Map_session:
    return err("upload_init: " & failureText(init.arm_Map_failure.failure))
  let session = init.arm_Map_session.session
  var off = 0
  while off < data.len:
    let n = min(ChunkBytes, data.len - off)
    let r = h.invoke(StorageUploadChunkRequest(session: session, data: @(data[off ..< off + n]))).valueOr:
      return err("upload_chunk at " & $off & ": " & describe(error))
    if r.kind != StorageUploadChunkResponseKind.Map_bytes:
      return err("upload_chunk at " & $off & ": " & failureText(r.arm_Map_failure.failure))
    off += n
  let fin = h.invoke(StorageUploadFinalizeRequest(session: session)).valueOr:
    return err("upload_finalize: " & describe(error))
  if fin.kind != StorageUploadFinalizeResponseKind.Map_cid_locator:
    return err("upload_finalize: " & failureText(fin.arm_Map_failure.failure))
  ok(fin.arm_Map_cid_locator.cid)

proc verifyLocalSeed(
    h: RouteHandle, cid: string, expectedLen: int, seed: uint32
): Result[(int, uint64), string] =
  let dl = h.invoke(StorageDownloadInitRequest(cid: cid, local: Opt.some(true))).valueOr:
    return err("download_init: " & describe(error))
  if dl.kind != StorageDownloadInitResponseKind.Map_session_size:
    return err("download_init: " & failureText(dl.arm_Map_failure.failure))
  let dsession = dl.arm_Map_session_size.session
  let declaredSize = dl.arm_Map_session_size.size
  var x = seed
  var total = 0
  for _ in 0 ..< 65536:
    let c = h.invoke(
      StorageDownloadChunkRequest(session: dsession, max: Opt.some(uint32(ChunkBytes)))
    ).valueOr:
      return err("download_chunk at " & $total & ": " & describe(error))
    if c.kind != StorageDownloadChunkResponseKind.Map_data_eof:
      return err("download_chunk at " & $total & ": " & failureText(c.arm_Map_failure.failure))
    for b in c.arm_Map_data_eof.data:
      let want = nextByte(x)
      if b != want:
        return err("byte mismatch at offset " & $total & " (cid " & cid & ")")
      inc total
    if c.arm_Map_data_eof.eof:
      break
  if total != expectedLen:
    return err("read back " & $total & " bytes, expected " & $expectedLen & " (cid " & cid & ")")
  ok((total, declaredSize))

proc storageRoundTrip*(h: RouteHandle): Result[string, string] =
  ## §5 step 2: puts 1 MiB and reads it back through storage_module's route, byte-for-byte.
  let data = makePayload(RoundTripBytes, DefaultSeed)
  let t0 = getMonoTime()
  let cid = ?h.putBytes("m27-demo.bin", data)
  let (readLen, declaredSize) = ?h.verifyLocalSeed(cid, RoundTripBytes, DefaultSeed)
  let ms = (getMonoTime() - t0).inMilliseconds
  ok(
    "put " & $data.len & " bytes as cid " & cid & " (size " & $declaredSize &
      "), read back " & $readLen & " equal bytes in " & $ms & " ms"
  )

proc storagePut1m*(h: RouteHandle, cidFile: string): Result[string, string] =
  ## Puts deterministic 1 MiB payload and writes its CID to `cidFile` for persistence checks
  ## (§5 step 6 background/resume and 10x kill test).
  let data = makePayload(RoundTripBytes, DefaultSeed)
  let t0 = getMonoTime()
  let cid = ?h.putBytes("m27-persist.bin", data)
  try:
    let tmp = cidFile & ".tmp"
    writeFile(tmp, cid & "\n")
    moveFile(tmp, cidFile)
  except OSError as e:
    return err("cannot save cid to " & cidFile & ": " & e.msg)
  except IOError as e:
    return err("cannot write cid to " & cidFile & ": " & e.msg)
  let ms = (getMonoTime() - t0).inMilliseconds
  ok("put 1 MiB as cid " & cid & " (saved to " & cidFile & ") in " & $ms & " ms")

proc storageVerify1m*(h: RouteHandle, cidFile: string): Result[string, string] =
  ## Reads CID from `cidFile`, downloads locally from storage_module, verifies all 1 MiB bytes.
  var cid = ""
  try:
    cid = readFile(cidFile).strip()
  except IOError as e:
    return err("cannot read cid from " & cidFile & ": " & e.msg)
  if cid.len == 0:
    return err("empty cid file " & cidFile)
  let t0 = getMonoTime()
  let (readLen, declaredSize) = ?h.verifyLocalSeed(cid, RoundTripBytes, DefaultSeed)
  let ms = (getMonoTime() - t0).inMilliseconds
  ok(
    "verified cid " & cid & " (size " & $declaredSize & "): read back " & $readLen &
      " equal bytes in " & $ms & " ms"
  )

# §5 step 8 (C2): object on the host desktop storage node, fetched over the network.

proc storageConnect*(h: RouteHandle, peerId, address: string): Result[string, string] =
  let t0 = getMonoTime()
  let r = h.invoke(
    StorageConnectRequest(peer_id: peerId, addrs: Opt.some(@[address]))
  ).valueOr:
    return err("connect: " & describe(error))
  if r.kind != StorageConnectResponseKind.Map:
    return err("connect: " & failureText(r.arm_Map_failure.failure))
  ok("connected to " & peerId & " at " & address & " in " & $(getMonoTime() - t0).inMilliseconds & " ms")

proc storageFetch*(h: RouteHandle, cid: string): Result[string, string] =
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

proc storageFetchedSeed*(
    h: RouteHandle, cid: string, id: uint64, expectedLen: int, seedHex: string
): Result[string, string] =
  ## Waits up to 300 s for background download to finish, then streams it locally and
  ## verifies every byte against the deterministic xorshift32 sequence seeded by `seedHex`.
  var seed: uint32
  try:
    seed = uint32(parseHexInt(seedHex))
  except ValueError as e:
    return err("bad seed hex " & seedHex & ": " & e.msg)
  let t0 = getMonoTime()
  var last = (0'u64, 0'u64, false)
  for _ in 0 ..< 1500:
    last = ?h.fetchStatus(cid, id)
    if last[2]:
      break
    sleep(200)
  if not last[2]:
    return err("download did not finish in 300 s: blocks " & $last[0] & " of " & $last[1])
  let waited = (getMonoTime() - t0).inMilliseconds
  let (readLen, _) = ?h.verifyLocalSeed(cid, expectedLen, seed)
  ok(
    "download finished (blocks " & $last[0] & " of " & $last[1] & ") " & $waited &
      " ms after wait began; verified all " & $readLen & " bytes (seed 0x" & seedHex & ")"
  )
