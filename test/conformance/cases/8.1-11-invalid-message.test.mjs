// §8.1 unknown type, non-JSON text, or a binary frame: close with 4400.
import { test } from "node:test";
import assert from "node:assert/strict";
import { raw } from "../helpers.mjs";

for (const [label, frame] of [
  ["an unknown type", JSON.stringify({ type: "start" })],
  ["text that is not JSON", "not json"],
  ["JSON that is not an object", "[1]"],
  ["a binary frame", Buffer.from(JSON.stringify({ type: "ping" }))],
]) {
  test(`${label} closes with 4400`, async () => {
    const socket = raw();
    await socket.opened;
    socket.ws.send(frame);
    assert.equal((await socket.closed).code, 4400);
  });
}
