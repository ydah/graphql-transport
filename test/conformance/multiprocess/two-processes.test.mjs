// Step 4: an event triggered by a process without connections reaches connections in every server process.
import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { client, execute, settle, sleep, subscribe, uniqueId } from "../helpers.mjs";

test("every connection across 2 processes receives the event once", async (t) => {
  const connections = [];
  t.after(() => Promise.all(connections.map((c) => c.dispose())));
  const pids = new Set();
  const connect = async () => {
    const c = client({ lazy: false });
    const [{ data }] = await execute(c, { query: "{ serverPid }" });
    connections.push(c);
    pids.add(data.serverPid);
  };
  await connect();
  // Which idle process accepts is up to the kernel; stalling the first one sends new connections to the other, once it
  // has started. Puma's threads still accept as many as there are threads, so connect more at a time.
  while (pids.size < 2 && connections.length < 60) {
    const blocked = execute(connections[0], { query: "{ blockProcess(seconds: 1) }" });
    await sleep(100);
    await Promise.all(Array.from({ length: 4 }, connect));
    await blocked;
  }
  assert.equal(pids.size, 2, `connections reached ${pids.size} process(es)`);

  const id = uniqueId("multiprocess");
  const subs = connections.map((c) => subscribe(c, { query: `subscription { postUpdated(id: "${id}") { post { id title } } }` }));
  await Promise.all(connections.map(settle));
  await sleep(300); // SUBSCRIBE reaches Redis, or LISTEN PostgreSQL, after the subscription is registered

  execFileSync("bundle", ["exec", "ruby", "test/conformance/server/trigger.rb", id, "from-job"], { stdio: "inherit" });

  for (const sub of subs) {
    assert.deepEqual(await sub.next(5000), { data: { postUpdated: { post: { id, title: "from-job" } } } });
  }
  await sleep(500);
  assert.deepEqual(subs.map((sub) => sub.pending), subs.map(() => 0), "no duplicate deliveries");
});
