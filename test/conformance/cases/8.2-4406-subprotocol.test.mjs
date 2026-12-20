// §8.2 4406: the subprotocol is not graphql-transport-ws.
// A client that offered another subprotocol fails the handshake itself, because the server selects none
// (RFC 6455 §4.1); only a client that offered no subprotocol reads the 4406 close frame.
import { test } from "node:test";
import assert from "node:assert/strict";
import { raw } from "../helpers.mjs";

test("the legacy graphql-ws subprotocol is not selected, so the client aborts the handshake", async () => {
  const socket = raw({ protocol: "graphql-ws" });
  await assert.rejects(socket.opened, /Server sent no subprotocol/);
});

test("no subprotocol closes with 4406", async () => {
  const socket = raw({ protocol: null });
  assert.deepEqual(await socket.closed, { code: 4406, reason: "Subprotocol not acceptable" });
});
