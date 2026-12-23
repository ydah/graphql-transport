// §8.2 4408: no connection_init within connection_init_timeout (5 seconds on the test server).
import { test } from "node:test";
import assert from "node:assert/strict";
import { raw } from "../helpers.mjs";

test("a connection without connection_init closes with 4408 after the timeout", async () => {
  const socket = raw();
  await socket.opened;
  const openedAt = Date.now();
  assert.deepEqual(await socket.closed, { code: 4408, reason: "Connection initialisation timeout" });
  assert.ok(Date.now() - openedAt >= 4900, "not before the timeout");
});

test("an acknowledged connection is not closed by the init timeout", async () => {
  const socket = raw();
  await socket.init();
  await new Promise((resolve) => setTimeout(resolve, 5300));
  socket.send({ type: "ping" });
  assert.deepEqual(await socket.next(), { type: "pong" });
  socket.ws.close();
});
