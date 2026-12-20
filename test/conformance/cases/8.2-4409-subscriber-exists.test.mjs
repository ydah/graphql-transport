// §8.2 4409: the official client reusing an id (through generateID) is closed with 4409.
import { test } from "node:test";
import assert from "node:assert/strict";
import { client, execute } from "../helpers.mjs";

test("two operations with the same id close with 4409", async () => {
  const c = client({ generateID: () => "same" });
  const slow = execute(c, { query: "{ slow(seconds: 0.5) }" });
  const second = execute(c, { query: "{ ping }" });
  await assert.rejects(second, (event) => event.code === 4409);
  await assert.rejects(slow, (event) => event.code === 4409);
  await c.dispose();
});
