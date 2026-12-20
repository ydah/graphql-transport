// §8.2 4403: authentication failure. An Origin outside allowed_origins is refused before the upgrade (§9.2).
import { test } from "node:test";
import assert from "node:assert/strict";
import { client, execute, rejectedUpgradeStatus, raw } from "../helpers.mjs";

test("the official client sees 4403 when on_connect rejects", async () => {
  const c = client({ connectionParams: { reject: true } });
  await assert.rejects(execute(c, { query: "{ ping }" }), (event) => event.code === 4403);
  await c.dispose();
});

test("an Origin outside allowed_origins gets HTTP 403 instead of an upgrade", async () => {
  assert.equal(await rejectedUpgradeStatus({ Origin: "http://evil.example" }), 403);
});

test("an allowed Origin is upgraded", async () => {
  const socket = raw({ headers: { Origin: "http://allowed.example" } });
  await socket.init();
  socket.ws.close();
});
