// §8.1 subscribe whose payload has no query string: close with 4400.
import { test } from "node:test";
import assert from "node:assert/strict";
import { raw } from "../helpers.mjs";

for (const [label, payload] of [["no query", {}], ["non-string query", { query: 1 }], ["no payload", undefined]]) {
  test(`subscribe with ${label} closes with 4400`, async () => {
    const socket = raw();
    await socket.init();
    socket.send({ id: "1", type: "subscribe", payload });
    assert.equal((await socket.closed).code, 4400);
  });
}
