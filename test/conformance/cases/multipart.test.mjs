// The multipart subscription protocol, with the HttpLink of the official Apollo Client.
import { test } from "node:test";
import assert from "node:assert/strict";
import { ApolloClient, HttpLink, InMemoryCache, gql } from "@apollo/client";
import { HTTP, sleep, subscribe, trigger, uniqueId } from "../helpers.mjs";

const client = () => {
  const link = new HttpLink({ uri: `${HTTP}/graphql/stream`, headers: { "x-user": "alice" } });
  const apollo = new ApolloClient({ cache: new InMemoryCache(), link });
  return {
    subscribe({ query }, observer) {
      const running = apollo.subscribe({ query: gql(query), fetchPolicy: "no-cache" }).subscribe(observer);
      return () => running.unsubscribe();
    },
  };
};
const postUpdated = (id) => ({ query: `subscription { postUpdated(id: "${id}") { post { title } } }` });
const subscribers = async (id) => Number(await (await fetch(`${HTTP}/subscribers?id=${id}`)).text());
const until = async (id, count) => {
  for (let i = 0; i < 100 && await subscribers(id) !== count; i++) await sleep(100);
  assert.equal(await subscribers(id), count);
};
const title = (result) => result.data.postUpdated.post.title;

test("a subscription receives each event at once until unsubscribe completes it", async () => {
  const id = uniqueId("multipart");
  const sub = subscribe(client(), postUpdated(id));
  await until(id, 1);
  await trigger(id, "hello");
  assert.equal(title(await sub.next()), "hello");
  await sleep(1500); // longer than keepalive
  await trigger(id, "final");
  assert.equal(title(await sub.next()), "final");
  await sub.done;
  assert.equal(sub.pending, 0);
});

test("a validation error arrives as a result", async () => {
  const sub = subscribe(client(), { query: "subscription { nope }" });
  assert.match((await sub.next()).error.message, /Field 'nope' doesn't exist/);
  await sub.done;
});

test("the server releases a subscription after its client has gone", async () => {
  const id = uniqueId("multipart-gone");
  const sub = subscribe(client(), postUpdated(id));
  await until(id, 1);
  sub.dispose();
  await until(id, 0);
});
