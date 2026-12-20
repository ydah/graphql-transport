// §8.1 connection_init (first): on_connect's context reaches operations; false closes with 4403.
import { test } from "node:test";
import assert from "node:assert/strict";
import { client, execute } from "../helpers.mjs";

test("the context returned by on_connect is used by operations", async () => {
  const c = client({ connectionParams: { user: "alice" } });
  assert.deepEqual(await execute(c, { query: "{ viewer }" }), [{ data: { viewer: "alice" } }]);
  await c.dispose();
});

test("on_connect returning false closes with 4403", async () => {
  const c = client({ connectionParams: { reject: true } });
  await assert.rejects(execute(c, { query: "{ ping }" }), (event) => event.code === 4403 && event.reason === "Forbidden");
  await c.dispose();
});
