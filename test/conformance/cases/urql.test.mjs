// urql, which reads the event stream of a subscription itself.
import { test } from "node:test";
import assert from "node:assert/strict";
import { Client, fetchExchange } from "@urql/core";
import { HTTP, sleep, subscribe, trigger, uniqueId } from "../helpers.mjs";

test("fetchSubscriptions receives each event at once until the subscription completes", async () => {
  const urql = new Client({ url: `${HTTP}/graphql/stream`, exchanges: [fetchExchange], fetchSubscriptions: true });
  const client = {
    subscribe({ query }, { next, complete }) {
      const running = urql.subscription(query, {}).subscribe((result) => (result.hasNext ? next(result) : complete()));
      return () => running.unsubscribe();
    },
  };
  const id = uniqueId("urql");
  const sub = subscribe(client, { query: `subscription { postUpdated(id: "${id}") { post { title } } }` });
  const subscribers = async () => Number(await (await fetch(`${HTTP}/subscribers?id=${id}`)).text());
  for (let i = 0; i < 100 && await subscribers() !== 1; i++) await sleep(100);
  for (const title of ["hello", "final"]) {
    await trigger(id, title);
    const { data, error } = await sub.next();
    assert.deepEqual([data, error], [{ postUpdated: { post: { title } } }, undefined]);
  }
  await sub.done;
  assert.equal(await subscribers(), 0);
});
