// Load test for docs/load-test.md (procedure step 7). Run from test/conformance so graphql-ws resolves:
//   node ../load/load.mjs idle <connections>
//   node ../load/load.mjs latency <broadcast|per-subscriber> <seconds>
import { client, execute, settle, sleep, subscribe } from "../conformance/helpers.mjs";

const HTTP = process.env.GRAPHQL_TRANSPORT_URL.replace(/^ws/, "http").replace(/\/graphql$/, "");
const [mode, arg, seconds = "30"] = process.argv.slice(2);

async function idle(count) {
  const clients = [];
  for (let i = 0; i < count; i += 100) {
    const batch = Array.from({ length: Math.min(100, count - i) }, () => client({ lazy: false }));
    await Promise.all(batch.map((c) => execute(c, { query: "{ ping }" })));
    clients.push(...batch);
  }
  console.log(JSON.stringify({ mode: "idle", connections: clients.length }));
  await sleep(Number(process.env.HOLD_MS ?? 15000));
  await Promise.all(clients.map((c) => c.dispose()));
}

async function latency(kind, duration) {
  const fields = kind === "broadcast" ? "id title" : "id title viewer";
  const id = `load-${kind}-${Date.now()}`;
  const subscribers = 100;
  const rate = 10;
  const latencies = [];
  const clients = Array.from({ length: subscribers }, (_, n) => client({ lazy: false, connectionParams: { user: `u${n}` } }));
  const received = clients.map(() => 0);
  clients.forEach((c, n) => {
    c.subscribe({ query: `subscription { postUpdated(id: "${id}") { post { ${fields} } } }` }, {
      next: (result) => { received[n] += 1; latencies.push(performance.timeOrigin + performance.now() - Number(result.data.postUpdated.post.title)); },
      error: (e) => { console.error("subscription error", e); process.exitCode = 1; },
      complete: () => {},
    });
  });
  await Promise.all(clients.map(settle));
  await sleep(300);

  const events = duration * rate;
  let failedTriggers = 0;
  const started = performance.now();
  for (let i = 0; i < events; i++) {
    const due = started + (i * 1000) / rate;
    await sleep(Math.max(0, due - performance.now()));
    const response = await fetch(`${HTTP}/trigger?id=${id}&title=${performance.timeOrigin + performance.now()}`);
    if (!response.ok) failedTriggers += 1;
  }
  await sleep(2000);
  latencies.sort((a, b) => a - b);
  const at = (q) => latencies[Math.min(latencies.length - 1, Math.floor(q * latencies.length))];
  console.log(JSON.stringify({
    mode: "latency", kind, subscribers, rate, seconds: duration, events, failedTriggers,
    expected: events * subscribers, delivered: latencies.length,
    missing: received.reduce((sum, r) => sum + Math.max(0, events - r), 0),
    duplicated: received.reduce((sum, r) => sum + Math.max(0, r - events), 0),
    p50_ms: +at(0.5).toFixed(2), p99_ms: +at(0.99).toFixed(2), max_ms: +latencies.at(-1).toFixed(2),
  }));
  await Promise.all(clients.map((c) => c.dispose()));
}

if (mode === "idle") await idle(Number(arg));
else await latency(arg, Number(seconds));
