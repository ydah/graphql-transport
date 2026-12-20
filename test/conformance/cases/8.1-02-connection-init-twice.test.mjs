// §8.1 connection_init (second and later): close with 4429.
import { test } from "node:test";
import assert from "node:assert/strict";
import { raw } from "../helpers.mjs";

test("a second connection_init closes with 4429", async () => {
  const socket = raw();
  await socket.init();
  socket.send({ type: "connection_init" });
  assert.deepEqual(await socket.closed, { code: 4429, reason: "Too many initialisation requests" });
});
