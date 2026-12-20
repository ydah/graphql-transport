// §8.2 4500: an exception that graphql-ruby does not turn into a GraphQL error.
import { test } from "node:test";
import assert from "node:assert/strict";
import { client, execute } from "../helpers.mjs";

test("a resolver raising a Ruby exception closes with 4500", async () => {
  const c = client();
  await assert.rejects(execute(c, { query: "{ boom }" }), (event) => event.code === 4500 && event.reason === "Internal server error");
  await c.dispose();
});
