// §8.1 complete for an unknown id: ignored, the connection stays open.
import { test } from "node:test";
import assert from "node:assert/strict";
import { raw } from "../helpers.mjs";

test("complete for an unknown id is ignored", async () => {
  const socket = raw();
  await socket.init();
  socket.send({ id: "unknown", type: "complete" });
  socket.send({ id: "1", type: "subscribe", payload: { query: "{ ping }" } });
  assert.deepEqual(await socket.next(), { id: "1", type: "next", payload: { data: { ping: "pong" } } });
  socket.ws.close();
});
