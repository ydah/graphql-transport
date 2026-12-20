// §8.1 subscribe before connection_ack: close with 4401.
import { test } from "node:test";
import assert from "node:assert/strict";
import { raw } from "../helpers.mjs";

test("subscribe before connection_ack closes with 4401", async () => {
  const socket = raw();
  await socket.opened;
  socket.send({ id: "1", type: "subscribe", payload: { query: "{ ping }" } });
  assert.deepEqual(await socket.closed, { code: 4401, reason: "Unauthorized" });
});
