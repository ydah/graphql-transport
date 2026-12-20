// §8.2 4400: a message over max_message_bytes (64 KiB by default).
import { test } from "node:test";
import assert from "node:assert/strict";
import { raw } from "../helpers.mjs";

test("a message over 64 KiB closes with 4400", async () => {
  const socket = raw();
  await socket.init();
  socket.send({ id: "1", type: "subscribe", payload: { query: `{ ping } # ${"x".repeat(64 * 1024)}` } });
  assert.equal((await socket.closed).code, 4400);
});

test("a message just under the limit is accepted", async () => {
  const socket = raw();
  await socket.init();
  const message = { id: "1", type: "subscribe", payload: { query: "{ ping } # " } };
  message.payload.query += "x".repeat(64 * 1024 - JSON.stringify(message).length);
  socket.send(message);
  assert.equal((await socket.next()).type, "next");
  socket.ws.close();
});
