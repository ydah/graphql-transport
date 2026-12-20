// §8.1 pong: no reply, and the connection stays open.
import { test } from "node:test";
import assert from "node:assert/strict";
import { raw } from "../helpers.mjs";

test("pong is accepted silently", async () => {
  const socket = raw();
  await socket.init();
  socket.send({ type: "pong" });
  socket.send({ type: "ping" });
  assert.deepEqual(await socket.next(), { type: "pong" }, "the first reply answers the ping, not the pong");
  socket.ws.close();
});
