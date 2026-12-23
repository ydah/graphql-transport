// GraphQL over HTTP, with the audits of the official graphql-http package.
import { test } from "node:test";
import assert from "node:assert/strict";
import { serverAudits } from "graphql-http";
import { HTTP } from "../helpers.mjs";

for (const audit of serverAudits({ url: `${HTTP}/graphql/http` })) {
  test(`${audit.id} ${audit.name}`, async () => {
    const result = await audit.fn();
    assert.equal(result.status, "ok", result.reason);
  });
}
