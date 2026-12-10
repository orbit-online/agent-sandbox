// Claude Desktop's notify.js as patch-asar.sh writes it, against a fake Electron and session manager, in node:
// node claude-desktop-notify.js FILE, FILE the patched agent-sandbox-notify.js, its session manager chunk beside it
// (index.chunk-m.js, export t) replaced by the fake. Checks that a notice reaches its session wrapped in <mcp-event>, an
// archived one unarchived first, a retryable failure sent again, one the session doesn't take or for a session the app
// doesn't have started as a new session (in the session's folder, or the home), and malformed notices dropped
"use strict";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const Module = require("node:module");
const net = require("node:net");
const os = require("node:os");
const path = require("node:path");

const file = path.resolve(process.argv[2]);
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "claude-desktop-notify-"));
process.env.HOME = tmp;
process.env.AGENT_SANDBOX_NOTIFY = path.join(tmp, "notify.sock");

const id = (n) => `local_${n}0000000-0000-4000-8000-000000000000`;
const sessions = {
  [id(1)]: { cwd: "/srv/one", answers: [{ delivered: true }] },
  [id(2)]: { cwd: "/srv/two", isArchived: true, answers: [{ delivered: true }] },
  [id(3)]: { cwd: "/srv/three", answers: [{ delivered: false, retryable: true }, { delivered: true }] },
  [id(4)]: { cwd: "/srv/four", answers: [{ delivered: false, reason: "busy" }] },
};
const calls = [];
const manager = {
  getSession: async (s) => sessions[s] ?? null,
  unarchiveSession: (s) => calls.push(["unarchive", s]),
  sendMessage: async (s, text, _attachments, options) => {
    assert.equal(options.origin.kind, "auto-continuation");
    assert.ok(options.messageUuid);
    calls.push(["send", s, text]);
    return sessions[s].answers.shift();
  },
  startSession: async (options) => calls.push(["start", options]),
};
fs.writeFileSync(path.join(path.dirname(file), "index.chunk-m.js"), "exports.t={claudeCodeSessionManager:global.fakeManager}");
global.fakeManager = manager;

const app = { whenReady: () => Promise.resolve(), hasSingleInstanceLock: () => true };
const resolve = Module._resolveFilename;
Module._resolveFilename = function (request, ...rest) {
  return request === "electron" ? "electron" : resolve.call(this, request, ...rest);
};
require.cache.electron = { id: "electron", filename: "electron", loaded: true, exports: { app } };
require(file);

const event = (server, content) => `<mcp-event server="${server}">\n${content}\n</mcp-event>`;
(async () => {
  for (let i = 0; i < 100 && !fs.existsSync(process.env.AGENT_SANDBOX_NOTIFY); i++) await new Promise((r) => setTimeout(r, 20));
  const lines = [
    { session: id(1), server: "osticket-production", content: "one" },
    { session: id(2), server: "alarma", content: "two" },
    { session: id(3), server: "alarma", content: "three" },
    { session: id(4), server: "alarma", content: "four" },
    { session: id(5), server: "alarma", content: "five" },
    { session: id(1), server: "alarma", content: "<b>markup</b>" },
    { session: "10000000-0000-4000-8000-000000000000", server: "alarma", content: "a Paseo id" },
  ].map((n) => JSON.stringify(n));
  await new Promise((done, fail) => {
    const c = net.createConnection(process.env.AGENT_SANDBOX_NOTIFY);
    c.on("error", fail).on("close", done);
    c.end(lines.concat(["not json"]).join("\n") + "\n");
  });
  for (let i = 0; i < 100 && calls.filter((c) => c[0] === "start").length < 2; i++) await new Promise((r) => setTimeout(r, 20));
  await new Promise((r) => setTimeout(r, 100));
  const of = (s) => calls.filter((c) => c[1] === s || c[1]?.message?.includes(s));
  assert.deepEqual(of(id(1)), [["send", id(1), event("osticket-production", "one")]]);
  assert.deepEqual(of(id(2)), [["unarchive", id(2)], ["send", id(2), event("alarma", "two")]]);
  assert.deepEqual(of(id(3)), [["send", id(3), event("alarma", "three")], ["send", id(3), event("alarma", "three")]]);
  const starts = calls.filter((c) => c[0] === "start").map((c) => c[1]);
  assert.deepEqual(
    starts.sort((a, b) => a.message.localeCompare(b.message)),
    [
      { cwd: tmp, title: "alarma event", message: event("alarma", "five") },
      { cwd: "/srv/four", title: "alarma event", message: event("alarma", "four") },
    ],
  );
  assert.equal(calls.length, 8, JSON.stringify(calls));
  fs.rmSync(tmp, { recursive: true });
  console.log("claude-desktop-notify: ok");
})().catch((error) => {
  console.error(error);
  process.exit(1);
});
