// §8.2 1013: the outbox exceeds max_outbox (1,000 messages by default).
import { test } from "node:test";
import assert from "node:assert/strict";
import { raw, trigger, uniqueId } from "../helpers.mjs";

// The trigger endpoint runs every trigger in one fiber without yielding, so the writer cannot drain in between.
test("more queued messages than max_outbox close with 1013", async () => {
  const id = uniqueId("flood");
  const socket = raw();
  await socket.init();
  socket.send({ id: "1", type: "subscribe", payload: { query: `subscription { postUpdated(id: "${id}") { post { id } } }` } });
  socket.send({ type: "ping" });
  assert.deepEqual(await socket.next(), { type: "pong" });
  await trigger(id, "flood", 1001);
  assert.deepEqual(await socket.closed, { code: 1013, reason: "Try again later" });
});

test("max_outbox messages in one burst are all delivered", async () => {
  const id = uniqueId("burst");
  const socket = raw();
  await socket.init();
  socket.send({ id: "1", type: "subscribe", payload: { query: `subscription { postUpdated(id: "${id}") { post { id } } }` } });
  socket.send({ type: "ping" });
  await socket.next();
  await trigger(id, "burst", 1000);
  for (let i = 0; i < 1000; i++) assert.equal((await socket.next()).type, "next");
  socket.ws.close();
});

// Every trigger is its own request, so the writer runs in between and only the network holds the messages back.
test("a client that stops reading is closed with 1013", async () => {
  const id = uniqueId("stalled");
  const socket = raw();
  await socket.init();
  socket.send({ id: "1", type: "subscribe", payload: { query: `subscription { postUpdated(id: "${id}") { post { title } } }` } });
  socket.send({ type: "ping" });
  await socket.next();
  socket.ws.pause();
  for (let i = 0; i < 1200; i++) await trigger(id, "stalled", 1, 100_000);
  socket.ws.resume();
  assert.deepEqual(await socket.closed, { code: 1013, reason: "Try again later" });
});
