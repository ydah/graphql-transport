// §8.1 subscribe with the id of a running operation: close with 4409.
import { test } from "node:test";
import assert from "node:assert/strict";
import { raw } from "../helpers.mjs";

test("a second subscribe with a running id closes with 4409", async () => {
  const socket = raw();
  await socket.init();
  const subscribe = { id: "dup", type: "subscribe", payload: { query: 'subscription { postUpdated(id: "dup") { post { id } } }' } };
  socket.send(subscribe);
  socket.send(subscribe);
  assert.deepEqual(await socket.closed, { code: 4409, reason: "Subscriber for dup already exists" });
});

test("an id can be reused once its query has completed", async () => {
  const socket = raw();
  await socket.init();
  const query = { id: "again", type: "subscribe", payload: { query: "{ ping }" } };
  for (let i = 0; i < 2; i++) {
    socket.send(query);
    assert.equal((await socket.next()).type, "next");
    assert.deepEqual(await socket.next(), { id: "again", type: "complete" });
  }
  socket.ws.close();
});
