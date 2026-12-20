// §8.2 4429: connection_init sent twice back to back.
import { test } from "node:test";
import assert from "node:assert/strict";
import { raw } from "../helpers.mjs";

test("two connection_init messages close with 4429", async () => {
  const socket = raw();
  await socket.opened;
  socket.send({ type: "connection_init" });
  socket.send({ type: "connection_init" });
  assert.deepEqual(await socket.next(), { type: "connection_ack" });
  assert.deepEqual(await socket.closed, { code: 4429, reason: "Too many initialisation requests" });
});
