## spike_storage.nim: §5 step 2 of the mobile plan through storage_module's typed calls. Its
## own file, since storage's and delivery's calls each define the `lcn.metrics_source` types.

{.push raises: [], gcsafe.}

import std/[monotimes, times]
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
