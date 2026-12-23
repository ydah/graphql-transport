// GraphQL over SSE, distinct connections mode, with the official graphql-sse client.
import { test } from "node:test";
import assert from "node:assert/strict";
import { HTTP, execute, sleep, sseClient, subscribe, trigger, uniqueId } from "../helpers.mjs";

const connected = () => {
  let resolve;
  const promise = new Promise((r) => { resolve = r; });
  return { promise, on: { connected: () => resolve() } };
};
const post = (body, headers = {}) => fetch(`${HTTP}/graphql/stream`, {
  method: "POST",
  headers: { accept: "text/event-stream", "content-type": "application/json", ...headers },
  body: JSON.stringify(body),
});

test("a query and a mutation return one result", async () => {
  const c = sseClient({ headers: { "x-user": "alice" } });
  assert.deepEqual(await execute(c, { query: "{ viewer }" }), [{ data: { viewer: "alice" } }]);
  const mutation = { query: "mutation($t: String!) { echo(text: $t) }", variables: { t: "a\nb" } };
  assert.deepEqual(await execute(c, mutation), [{ data: { echo: "a\nb" } }]);
});

test("a validation error arrives as a result", async () => {
  const [result] = await execute(sseClient(), { query: "{ nope }" });
  assert.equal(result.errors[0].message, "Field 'nope' doesn't exist on type 'Query'");
});

test("a subscription receives the events of its topic until unsubscribe completes it", async () => {
  const id = uniqueId("sse");
  const { promise, on } = connected();
  const sub = subscribe(sseClient({ on }), { query: `subscription { postUpdated(id: "${id}") { post { title } } }` });
  await promise;
  const updated = (title) => ({ data: { postUpdated: { post: { title } } } });
  await trigger(id, "hello");
  assert.deepEqual(await sub.next(), updated("hello"));
  await trigger(`${id}-other`, "ignored");
  await trigger(id, "final");
  assert.deepEqual(await sub.next(), updated("final"));
  await sub.done;
  assert.equal(sub.pending, 0);
});

test("the server releases a subscription after its client has gone", async () => {
  const id = uniqueId("sse-gone");
  const { promise, on } = connected();
  const sub = subscribe(sseClient({ on }), { query: `subscription { postUpdated(id: "${id}") { post { title } } }` });
  await promise;
  const subscribers = async () => Number(await (await fetch(`${HTTP}/subscribers?id=${id}`)).text());
  assert.equal(await subscribers(), 1);
  sub.dispose();
  for (let i = 0; i < 50 && await subscribers() > 0; i++) await sleep(200);
  assert.equal(await subscribers(), 0);
});

test("requests that must not run are refused", async () => {
  const query = { query: "{ ping }" };
  assert.equal((await post(query, { origin: "http://evil.example" })).status, 403);
  assert.equal((await post(query, { "x-user": "reject" })).status, 403);
  assert.equal((await post(query, { "content-type": "text/plain" })).status, 415);
  assert.equal((await post({ query: "#".repeat(64 * 1024) })).status, 413);
});
