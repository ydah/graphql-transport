// GraphQL over SSE, single connection mode, with the official graphql-sse client.
import { test } from "node:test";
import assert from "node:assert/strict";
import { HTTP, execute, sleep, sseClient, subscribe, trigger, uniqueId } from "../helpers.mjs";

const URL = `${HTTP}/graphql/single`;
const client = (options = {}) => sseClient({ url: URL, singleConnection: true, ...options });
const postUpdated = (id) => ({ query: `subscription { postUpdated(id: "${id}") { post { title } } }` });
const updated = (title) => ({ data: { postUpdated: { post: { title } } } });
const subscribers = async (id) => Number(await (await fetch(`${HTTP}/subscribers?id=${id}`)).text());
const until = async (id, count) => {
  for (let i = 0; i < 50 && await subscribers(id) !== count; i++) await sleep(100);
  assert.equal(await subscribers(id), count);
};

test("operations of one client share one stream", async () => {
  let streams = 0;
  const c = client({ lazy: false, headers: { "x-user": "alice" }, on: { connected: () => { streams += 1; } } });
  const id = uniqueId("single");
  const [first, second] = [subscribe(c, postUpdated(id)), subscribe(c, postUpdated(`${id}-2`))];
  await until(id, 1);
  await until(`${id}-2`, 1);
  assert.deepEqual(await execute(c, { query: "{ viewer }" }), [{ data: { viewer: "alice" } }]);
  await trigger(`${id}-2`, "b");
  await trigger(id, "a");
  assert.deepEqual([await first.next(), await second.next()], [updated("a"), updated("b")]);
  await trigger(id, "final");
  assert.deepEqual(await first.next(), updated("final"));
  await first.done;
  second.dispose();
  await until(`${id}-2`, 0);
  assert.equal(streams, 1);
  c.dispose();
});

test("the server releases every subscription after the client has gone", async () => {
  const id = uniqueId("single-gone");
  const c = client();
  // Whether dispose() fails a subscription or completes it depends on the client's timing.
  for (let i = 0; i < 2; i++) subscribe(c, postUpdated(id)).done.catch(() => {});
  await until(id, 2);
  c.dispose();
  await until(id, 0);
});

test("the statuses match the reference implementation", async () => {
  const json = { "content-type": "application/json" };
  const send = async (method, { token, query = "", headers = {}, body } = {}) => {
    const all = { ...headers, ...(token && { "x-graphql-event-stream-token": token }) };
    return fetch(`${URL}${query}`, { method, headers: all, body: body && JSON.stringify(body) });
  };
  assert.equal((await send("PUT", { headers: { "x-user": "reject" } })).status, 403);
  const reserved = await send("PUT");
  assert.equal(reserved.status, 201);
  const token = await reserved.text();
  const stream = await fetch(`${URL}?token=${token}`, { headers: { accept: "text/event-stream" } });
  assert.equal(stream.status, 200);
  const op = (operationId, query = "{ ping }") => ({ token, headers: json, body: { query, extensions: { operationId } } });
  assert.equal((await send("GET", { token, headers: { accept: "text/event-stream" } })).status, 409);
  assert.equal((await send("POST", op("1", postUpdated("x").query))).status, 202);
  assert.equal((await send("POST", op("1"))).status, 409);
  assert.equal((await send("POST", op(undefined))).status, 400);
  assert.equal((await send("POST", op("2", "{ nope }"))).status, 400);
  assert.equal((await send("POST", { ...op("3"), token: "unknown" })).status, 404);
  assert.equal((await send("DELETE", { token, query: "?operationId=1" })).status, 200);
  assert.equal((await send("DELETE", { token })).status, 400);
  assert.equal((await send("DELETE", { query: "?operationId=1" })).status, 404);
  await stream.body.cancel();
});
