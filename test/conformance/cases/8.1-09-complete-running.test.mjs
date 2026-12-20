// §8.1 complete for a running id: stop the query, or delete the subscription.
import { test } from "node:test";
import assert from "node:assert/strict";
import { client, raw, settle, subscribe, sleep, trigger, uniqueId } from "../helpers.mjs";

test("complete stops a running query without a result", async () => {
  const socket = raw();
  await socket.init();
  socket.send({ id: "slow", type: "subscribe", payload: { query: "{ slow(seconds: 0.5) }" } });
  socket.send({ id: "slow", type: "complete" });
  socket.send({ id: "after", type: "subscribe", payload: { query: "{ ping }" } });
  assert.equal((await socket.next()).id, "after");
  assert.equal((await socket.next()).id, "after");
  await assert.rejects(socket.next(1000), /nothing received/, "the stopped query sends nothing");
  socket.ws.close();
});

test("complete deletes a subscription, so later events are not delivered", async () => {
  const id = uniqueId("complete");
  const c = client();
  const sub = subscribe(c, { query: `subscription { postUpdated(id: "${id}") { post { title } } }` });
  await settle(c);
  await trigger(id, "first");
  await sub.next();
  sub.dispose();
  await settle(c);
  await trigger(id, "second");
  await sleep(300);
  assert.equal(sub.pending, 0);
  await c.dispose();
});
