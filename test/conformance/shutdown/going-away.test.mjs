// §12: a server that stops closes every connection with 1001, and both official clients reconnect after that.
import { test } from "node:test";
import assert from "node:assert/strict";
import { client, raw, settle, sseClient, subscribe } from "../helpers.mjs";

test("SIGTERM closes WebSockets with 1001 and aborts event streams", async () => {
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
});
