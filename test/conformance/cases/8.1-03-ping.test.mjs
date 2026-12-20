// §8.1 ping: reply with pong, before and after connection_ack.
import { test } from "node:test";
import assert from "node:assert/strict";
import { raw } from "../helpers.mjs";

test("ping before connection_init gets pong", async () => {
  const socket = raw();
  await socket.opened;
  socket.send({ type: "ping" });
  assert.deepEqual(await socket.next(), { type: "pong" });
  socket.ws.close();
});

test("ping after connection_ack gets pong carrying the same payload", async () => {
  const socket = raw();
  await socket.init();
  socket.send({ type: "ping", payload: { at: 1 } });
  assert.deepEqual(await socket.next(), { type: "pong", payload: { at: 1 } });
  socket.ws.close();
});
