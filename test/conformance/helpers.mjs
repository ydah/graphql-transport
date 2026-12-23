import { createClient as createSSEClient } from "graphql-sse";
import { createClient } from "graphql-ws";
import WebSocket from "ws";

export const URL = process.env.GRAPHQL_TRANSPORT_URL ?? "ws://127.0.0.1:9292/graphql";
export const HTTP = URL.replace(/^ws/, "http").replace(/\/graphql$/, "");

export const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// A queue that hands pushed values to waiting readers, failing a read that waits longer than `ms`.
function inbox() {
  const values = [];
  const waiters = [];
  return {
    push(value) {
      const waiter = waiters.shift();
      if (waiter) waiter.resolve(value);
      else values.push(value);
    },
    next(ms = 5000) {
      if (values.length > 0) return Promise.resolve(values.shift());
      return new Promise((resolve, reject) => {
        const waiter = { resolve: (v) => { clearTimeout(timer); resolve(v); } };
        const timer = setTimeout(() => {
          waiters.splice(waiters.indexOf(waiter), 1);
          reject(new Error(`nothing received within ${ms}ms`));
        }, ms);
        waiters.push(waiter);
      });
    },
    get pending() { return values.length; },
  };
}

// The official graphql-ws client, without retries so that a close surfaces as an error.
export function client(options = {}) {
  return createClient({ url: URL, webSocketImpl: WebSocket, retryAttempts: 0, lazy: true, ...options });
}

// Runs a query or mutation to completion; resolves with every `next` payload.
export function execute(c, payload) {
  return new Promise((resolve, reject) => {
    const values = [];
    c.subscribe(payload, { next: (v) => values.push(v), error: reject, complete: () => resolve(values) });
  });
}

// Starts a subscription; `next()` waits for the following payload, `dispose()` sends complete.
export function subscribe(c, payload) {
  const received = inbox();
  let resolveDone, rejectDone;
  const done = new Promise((resolve, reject) => { resolveDone = resolve; rejectDone = reject; });
  const dispose = c.subscribe(payload, { next: (v) => received.push(v), error: rejectDone, complete: () => resolveDone() });
  return { next: (ms) => received.next(ms), get pending() { return received.pending; }, done, dispose };
}

// The official graphql-sse client in its distinct connections mode, the only one the server implements.
export function sseClient(options = {}) {
  return createSSEClient({ url: `${HTTP}/graphql/stream`, retryAttempts: 0, ...options });
}

// Waits until the server has read everything sent before: messages on one connection are handled in order.
export const settle = (c) => execute(c, { query: "{ ping }" });

export async function trigger(id, title, count = 1, padding = 0) {
  const response = await fetch(`${HTTP}/trigger?id=${encodeURIComponent(id)}&title=${encodeURIComponent(title)}&count=${count}&padding=${padding}`);
  if (!response.ok) throw new Error(`trigger failed: ${response.status}`);
}

export const uniqueId = (label) => `${label}-${process.pid}-${Math.random().toString(36).slice(2)}`;

// A bare socket for protocol violations the official client never commits.
export function raw({ protocol = "graphql-transport-ws", headers } = {}) {
  const ws = new WebSocket(URL, protocol ?? [], { headers });
  const received = inbox();
  ws.on("message", (data) => received.push(JSON.parse(data.toString())));
  const opened = new Promise((resolve, reject) => { ws.on("open", resolve); ws.on("error", reject); });
  const closed = new Promise((resolve) => ws.on("close", (code, reason) => resolve({ code, reason: reason.toString() })));
  return {
    ws,
    opened,
    closed,
    send: (message) => ws.send(typeof message === "string" ? message : JSON.stringify(message)),
    next: (ms) => received.next(ms),
    async init(payload) {
      await opened;
      this.send(payload ? { type: "connection_init", payload } : { type: "connection_init" });
      const ack = await received.next();
      if (ack.type !== "connection_ack") throw new Error(`expected connection_ack, got ${JSON.stringify(ack)}`);
    },
  };
}

// Resolves with the HTTP status when the server refuses the upgrade.
export function rejectedUpgradeStatus(headers) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(URL, "graphql-transport-ws", { headers });
    ws.on("unexpected-response", (_request, response) => { resolve(response.statusCode); ws.terminate(); });
    ws.on("open", () => { ws.close(); reject(new Error("upgrade was accepted")); });
    ws.on("error", () => {});
  });
}
