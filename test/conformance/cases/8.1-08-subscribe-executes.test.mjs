// §8.1 subscribe otherwise: run in a child task, following §8.3.
import { test } from "node:test";
import assert from "node:assert/strict";
import { client, execute, settle, subscribe, trigger, uniqueId } from "../helpers.mjs";

test("a query returns next then complete", async () => {
  const c = client();
  assert.deepEqual(await execute(c, { query: "{ ping }" }), [{ data: { ping: "pong" } }]);
  await c.dispose();
});

test("a mutation returns next then complete", async () => {
  const c = client();
  const result = await execute(c, { query: "mutation($t: String!) { echo(text: $t) }", variables: { t: "hi" } });
  assert.deepEqual(result, [{ data: { echo: "hi" } }]);
  await c.dispose();
});

test("a validation error arrives as an error message", async () => {
  const c = client();
  await assert.rejects(execute(c, { query: "{ nope }" }), (errors) =>
    Array.isArray(errors) && errors[0].message === "Field 'nope' doesn't exist on type 'Query'");
  await c.dispose();
});

test("a subscription receives only the events of its topic, without an empty initial next", async () => {
  const id = uniqueId("topic");
  const c = client({ connectionParams: { user: "alice" } });
  const sub = subscribe(c, { query: `subscription { postUpdated(id: "${id}") { post { id title viewer } } }` });
  await settle(c);
  assert.equal(sub.pending, 0, "the initial result has empty data, so no next is sent");
  await trigger(id, "hello");
  await trigger(`${id}-other`, "ignored");
  await trigger(id, "again");
  assert.deepEqual(await sub.next(), { data: { postUpdated: { post: { id, title: "hello", viewer: "alice" } } } });
  assert.deepEqual(await sub.next(), { data: { postUpdated: { post: { id, title: "again", viewer: "alice" } } } });
  sub.dispose();
  await c.dispose();
});

test("each subscriber gets a result built with its own context", async () => {
  const id = uniqueId("context");
  const alice = client({ connectionParams: { user: "alice" } });
  const bob = client({ connectionParams: { user: "bob" } });
  const query = `subscription { postUpdated(id: "${id}") { post { viewer } } }`;
  const subs = [subscribe(alice, { query }), subscribe(bob, { query })];
  await Promise.all([settle(alice), settle(bob)]);
  await trigger(id, "hello");
  const viewers = await Promise.all(subs.map(async (s) => (await s.next()).data.postUpdated.post.viewer));
  assert.deepEqual(viewers, ["alice", "bob"]);
  await Promise.all([alice.dispose(), bob.dispose()]);
});

test("a subscription whose subscribe returns a value sends it as the first next", async () => {
  const c = client();
  const sub = subscribe(c, { query: "subscription { greeted { greeting } }" });
  assert.deepEqual(await sub.next(), { data: { greeted: { greeting: "hello" } } });
  sub.dispose();
  await c.dispose();
});

test("a subscription failing before registration sends next with the errors, then complete", async () => {
  const c = client();
  const result = await execute(c, { query: "subscription { forbidden { post { id } } }" });
  assert.equal(result.length, 1);
  assert.equal(result[0].errors[0].message, "not allowed");
  await c.dispose();
});

test("unsubscribe with a final value sends next, then complete", async () => {
  const id = uniqueId("final");
  const c = client();
  const sub = subscribe(c, { query: `subscription { postUpdated(id: "${id}") { post { title } } }` });
  await settle(c);
  await trigger(id, "final");
  assert.deepEqual(await sub.next(), { data: { postUpdated: { post: { title: "final" } } } });
  await sub.done;
  await c.dispose();
});

test("unsubscribe without a value sends complete only", async () => {
  const id = uniqueId("stop");
  const c = client();
  const sub = subscribe(c, { query: `subscription { postUpdated(id: "${id}") { post { title } } }` });
  await settle(c);
  await trigger(id, "stop");
  await sub.done;
  assert.equal(sub.pending, 0);
  await c.dispose();
});

test("a slow operation does not block other messages on the connection", async () => {
  const c = client();
  const order = [];
  await Promise.all([
    execute(c, { query: "{ slow(seconds: 0.5) }" }).then(() => order.push("slow")),
    execute(c, { query: "{ ping }" }).then(() => order.push("ping")),
  ]);
  assert.deepEqual(order, ["ping", "slow"]);
  await c.dispose();
});
