// §8.2 4401: subscribe before connection_ack, even when connection_init follows right after.
import { test } from "node:test";
import assert from "node:assert/strict";
import { raw } from "../helpers.mjs";

test("subscribe sent ahead of connection_init closes with 4401", async () => {
  const socket = raw();
  await socket.opened;
  socket.send({ id: "1", type: "subscribe", payload: { query: "{ ping }" } });
  socket.send({ type: "connection_init" });
  assert.deepEqual(await socket.closed, { code: 4401, reason: "Unauthorized" });
});
