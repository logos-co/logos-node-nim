## spike_delivery.nim: §5 step 3 of the mobile plan through delivery_module's typed calls:
## node information, a subscription with its `message_received_event`s, and sends.

{.push raises: [], gcsafe.}

import std/[locks, monotimes, os, times]
import ./[spike_common, spike_docs]
import ./gen/delivery_module_calls

type Heard = object
  topic: array[256, char]
  topicLen: int
  payload: array[1024, char]
  payloadLen: int

var
  heardLock: Lock
  heard: array[32, Heard] # under heardLock
  heardCount: int # under heardLock
  subscribed: bool # under heardLock

initLock(heardLock)

proc failureText(f: DeliveryFailure): string =
  result = $f.code.kind
  if f.detail.isSome:
    result.add " (" & f.detail.get & ")"

proc onReceived(ev: DeliveryMessageReceivedEvent, user: pointer) {.nimcall, gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    acquire(heardLock)
    if heardCount < heard.len:
      let t = min(ev.content_topic.len, heard[heardCount].topic.len)
      for i in 0 ..< t:
        heard[heardCount].topic[i] = ev.content_topic[i]
      heard[heardCount].topicLen = t
      let p = min(ev.payload.len, heard[heardCount].payload.len)
      for i in 0 ..< p:
        heard[heardCount].payload[i] = char(ev.payload[i])
      heard[heardCount].payloadLen = p
      inc heardCount
    release(heardLock)

proc deliveryRoute*(set: RouteSet): Result[RouteHandle, string] =
  set.routeTo(deliveryDoc, [metricsDoc])

proc nodeInfo(h: RouteHandle, k: DeliveryNodeInfoIdKind): Result[string, string] =
  let r = h.invoke(DeliveryNodeInfoRequest(field: DeliveryNodeInfoId(kind: k))).valueOr:
    return err("node_info " & $k & ": " & describe(error))
  if r.kind != DeliveryNodeInfoResponseKind.Map_field_value:
    return err("node_info " & $k & ": " & failureText(r.arm_Map_failure.failure))
  ok(r.arm_Map_field_value.value)

proc deliveryInfo*(h: RouteHandle): Result[string, string] =
  ## node_state until `running` (the node starts its networking after `_MODULE_init`, up
  ## to 60 s), then the node's peer id and listen addresses.
  let t0 = getMonoTime()
  var state = ""
  for _ in 0 ..< 300:
    let st = h.invoke(DeliveryNodeStateRequest()).valueOr:
      return err("node_state: " & describe(error))
    if st.kind != DeliveryNodeStateResponseKind.Map_state:
      return err("node_state: " & failureText(st.arm_Map_failure.failure))
    state = $st.arm_Map_state.state.kind
    if st.arm_Map_state.state.kind == DeliveryNodeStatusKind.Running:
      break
    sleep(200)
  if state != $DeliveryNodeStatusKind.Running:
    return err("node_state " & state & " after 60 s")
  state.add " after " & $(getMonoTime() - t0).inMilliseconds & " ms"
  let peer = ?h.nodeInfo(DeliveryNodeInfoIdKind.Peer_id)
  let addrs = ?h.nodeInfo(DeliveryNodeInfoIdKind.Multiaddrs)
  ok("node_state " & state & ", peer_id " & peer & ", multiaddrs " & addrs)

proc deliverySubscribe*(h: RouteHandle, topic: string): Result[string, string] =
  ## Subscribes the node to `topic` and, once, this module to message_received_event.
  var first = false
  {.cast(gcsafe).}:
    acquire(heardLock)
    first = not subscribed
    subscribed = true
    release(heardLock)
  if first:
    discard h.subscribe(DeliveryMessageReceivedEvent, onReceived, nil, nil, nil).valueOr:
      return err("subscribe message_received_event: " & describe(error))
  let r = h.invoke(DeliverySubscribeRequest(content_topic: topic)).valueOr:
    return err("subscribe " & topic & ": " & describe(error))
  if r.kind != DeliverySubscribeResponseKind.Map:
    return err("subscribe " & topic & ": " & failureText(r.arm_Map_failure.failure))
  ok("subscribed to " & topic & (if first: ", and to message_received_event" else: ""))

proc deliverySend*(h: RouteHandle, topic, payload: string): Result[string, string] =
  let r = h.invoke(
    DeliverySendRequest(content_topic: topic, payload: @(payload.toOpenArrayByte(0, payload.high)))
  ).valueOr:
    return err("send: " & describe(error))
  if r.kind != DeliverySendResponseKind.Map_request_id:
    return err("send: " & failureText(r.arm_Map_failure.failure))
  ok("sent " & $payload.len & " bytes on " & topic)

proc deliveryWait*(topic: string, seconds: int): Result[string, string] =
  ## The first message_received_event on `topic`, within `seconds`.
  let until = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < until:
    var found = ""
    var n = 0
    {.cast(gcsafe).}:
      acquire(heardLock)
      n = heardCount
      for i in 0 ..< heardCount:
        var t = newString(heard[i].topicLen)
        for k in 0 ..< heard[i].topicLen:
          t[k] = heard[i].topic[k]
        if t == topic and found.len == 0:
          found = newString(heard[i].payloadLen)
          for k in 0 ..< heard[i].payloadLen:
            found[k] = heard[i].payload[k]
      release(heardLock)
    if found.len > 0:
      return ok("received on " & topic & ": " & found & " (" & $n & " events heard)")
    sleep(200)
  err("no message_received_event on " & topic & " within " & $seconds & " s")

proc deliveryHeard*(topic, payload: string): bool =
  ## Whether a message with this topic and payload was heard.
  {.cast(gcsafe).}:
    acquire(heardLock)
    for i in 0 ..< heardCount:
      var t = newString(heard[i].topicLen)
      for k in 0 ..< heard[i].topicLen:
        t[k] = heard[i].topic[k]
      var p = newString(heard[i].payloadLen)
      for k in 0 ..< heard[i].payloadLen:
        p[k] = heard[i].payload[k]
      if t == topic and p == payload:
        result = true
    release(heardLock)

