// §12: a server that stops closes every connection with 1001, and both official clients reconnect after that.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { setTimeout as sleep } from "node:timers/promises";
import { client, raw, settle, sseClient, subscribe } from "../helpers.mjs";

test("SIGTERM closes WebSockets with 1001, aborts event streams and calls on_disconnect for each", async () => {
  const query = 'subscription { postUpdated(id: "shutdown") { post { title } } }';
  const socket = raw();
  await socket.init();
  const c = client();
  const running = subscribe(c, { query });
  await settle(c);
  const connected = Promise.withResolvers();
  const events = subscribe(sseClient({ on: { connected: connected.resolve } }), { query });
  await connected.promise;

  const outcomes = Promise.all([
    socket.closed.then((close) => assert.deepEqual(close, { code: 1001, reason: "Going away" })),
    assert.rejects(running.done, (event) => event.code === 1001),
    assert.rejects(events.done, { name: "NetworkError" }),
  ]);
  process.kill(Number(process.env.FALCON_PID), "SIGTERM");
  await outcomes;

  let calls;
  for (let i = 0; i < 40 && calls !== 3; i++) {
    await sleep(50);
    calls = (await readFile(process.env.FALCON_LOG, "utf8")).match(/^disconnected /gm)?.length;
  }
  assert.equal(calls, 3);
});
