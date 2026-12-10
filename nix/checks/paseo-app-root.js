// The Paseo app root's index.js (nix/home/paseo) against a fake Electron, in node: node paseo-app-root.js DIR, DIR
// holding index.js with its require of Paseo's main.js pointed at ./stub-main.js. Checks the ready line (once, only
// for a window visible once loaded or when shown), that main.js can't set the desktop name, that a second
// instance's command line reaches main.js without the app root, the rest kept, and new-agent links
// (agent://new?q=PROMPT; paseo://new left alone): out of the command line main.js gets, the first instance's and a
// second one's, asked only once a window is up, a Start button for each provider ready and enabled, the agent started with the one picked through a
// fake of Paseo's CLI (the executable index.js runs it as) and opened through open-url, nothing on Cancel, an error for
// an empty or too long prompt, no provider ready and a failing CLI (without Chromium's log lines), and a link after --
// (the CLI's argument) or of another path left alone. Notices on the notify socket: each queued into its agent with
// send, a malformed one dropped
"use strict";
const assert = require("node:assert/strict");
const EventEmitter = require("node:events");
const Module = require("node:module");
const path = require("node:path");

const dir = path.resolve(process.argv[2]);
const fs = require("node:fs");
const os = require("node:os");

// Paseo's CLI as index.js runs it, process.argv[0]: logs its arguments, working directory and PASEO_DESKTOP_CLI, and
// answers provider ls, run and daemon status as Paseo's does with --json, after main.js's log lines; run fails while the file fail exists, after
// a log line of Chromium's, and provider ls lists no provider ready while the file none exists
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "paseo-app-root-"));
// The home the CLI runs in: the build's, /homeless-shelter, doesn't exist
process.env.HOME = tmp;
const cliLog = path.join(tmp, "cli.log");
const cliFail = path.join(tmp, "fail");
const cliNone = path.join(tmp, "none");
const fakeCli = path.join(tmp, "paseo-electron");
fs.writeFileSync(
  fakeCli,
  `#!${process.execPath}
const fs = require("node:fs");
const args = process.argv.slice(2);
fs.appendFileSync(${JSON.stringify(cliLog)}, JSON.stringify({ args, cwd: process.cwd(), cli: process.env.PASEO_DESKTOP_CLI }) + "\\n");
const rest = args.slice(2);
// main.js's log lines ahead of the CLI's output, as Paseo 0.18.0 prints them
console.log("15:44:55.667 \u203a [desktop] app startup { version: '0.18.0', platform: 'linux' }");
console.log("15:44:55.669 \u203a [linux-sandbox] { enabled: false, reason: 'Chromium default' }");
const providers = [
  { provider: "claude", label: "Claude", status: "available", enabled: "Enabled" },
  { provider: "opencode", label: "OpenCode", status: "unavailable", enabled: "Enabled" },
  { provider: "gemini", label: "Gemini", status: "available", enabled: "Disabled" },
  { provider: "codex", label: "Codex", status: "available", enabled: "Enabled" },
];
if (rest[0] === "provider") console.log(JSON.stringify(fs.existsSync(${JSON.stringify(cliNone)}) ? providers.slice(1, 3) : providers));
else if (rest[0] === "run" && fs.existsSync(${JSON.stringify(cliFail)})) {
  process.stderr.write("[102529:1202/144731.375927:ERROR:dbus/bus.cc:406] Failed to connect to the bus\\n");
  process.stderr.write("daemon not running\\n");
  process.exit(1);
}
else if (rest[0] === "run") console.log(JSON.stringify({ agentId: "ag-1", status: "created" }));
else if (rest[0] === "daemon") console.log(JSON.stringify({ serverId: "srv/1", localDaemon: "running" }));
else if (rest[0] === "send") console.log(JSON.stringify({ agentId: rest[rest.length - 1], status: "queued" }));
else process.exit(2);
`,
  { mode: 0o755 },
);
const cliCalls = () => (fs.existsSync(cliLog) ? fs.readFileSync(cliLog, "utf8").trim().split("\n").filter(Boolean).map(JSON.parse) : []);

const app = new EventEmitter();
app.whenReady = () => Promise.resolve();
app.hasSingleInstanceLock = () => true;
const notifySocket = path.join(tmp, "notify.sock");
process.env.AGENT_SANDBOX_NOTIFY = notifySocket;
app.setDesktopName = (name) => {
  app.desktopName = name;
};
// The dialogs asked, each answered by the next of answers (the index of a button)
const asked = [];
const answers = [];
const dialog = {
  showMessageBox: async (...args) => {
    const options = args[args.length - 1];
    asked.push({ parent: args.length > 1 ? args[0] : null, ...options });
    return { response: options.type === "question" ? answers.shift() : 0 };
  },
};
const windows = [];
const BrowserWindow = { getFocusedWindow: () => null, getAllWindows: () => windows };
const opened = [];
app.on("open-url", (event, url) => {
  event.preventDefault();
  opened.push(url);
});
const electron = { app, dialog, BrowserWindow };
const resolve = Module._resolveFilename;
Module._resolveFilename = function (request, ...rest) {
  return request === "electron" ? "electron" : resolve.call(this, request, ...rest);
};
require.cache.electron = { id: "electron", filename: "electron", loaded: true, exports: electron };

const out = [];
const write = process.stdout.write;
process.stdout.write = (chunk) => out.push(String(chunk));

process.argv = [fakeCli, dir, "--no-sandbox", "agent://new?q=first%20prompt", "agent://new/other?q=x"];
require(path.join(dir, "index.js"));
assert.deepEqual(global.mainArgv, [fakeCli, dir, "--no-sandbox", "agent://new/other?q=x"], "the link reached main.js");
assert.equal(app.desktopName, undefined, "main.js set the desktop name");
assert.equal(global.stubMainLoaded, true, "main.js wasn't required");

const win = (visible) => {
  const w = new EventEmitter();
  w.webContents = new EventEmitter();
  w.isDestroyed = () => false;
  w.isVisible = () => visible;
  return w;
};
const settle = () => new Promise((resolve) => setTimeout(resolve, 50));
const waitFor = async (what, cond) => {
  for (let i = 0; i < 200 && !cond(); i++) await settle();
  assert.ok(cond(), what);
};

(async () => {
await settle();
assert.deepEqual(asked, [], "asked before a window was up");
const hidden = win(false);
windows.push(hidden);
app.emit("browser-window-created", {}, hidden);
hidden.webContents.emit("did-finish-load");
assert.deepEqual(out, [], "ready printed for a hidden window");
hidden.isVisible = () => true;
hidden.emit("show");
assert.deepEqual(out, ["agent-sandbox: ready\n"], "no ready line once the window showed");
const second = win(true);
app.emit("browser-window-created", {}, second);
second.webContents.emit("did-finish-load");
assert.equal(out.length, 1, "ready printed twice");

app.emit("second-instance", {}, ["/x/Paseo", "--no-sandbox", dir, "/srv/project"], "/cwd");
assert.deepEqual(global.secondArgv, ["/x/Paseo", "--no-sandbox", "/srv/project"], "the app root reached main.js");
assert.equal(global.secondCwd, "/cwd");
app.emit("second-instance", {}, ["/x/Paseo", dir, "paseo://h/s/agent/a"], "/cwd");
assert.deepEqual(global.secondArgv, ["/x/Paseo", "paseo://h/s/agent/a"]);


// The first instance's link, asked once the window showed: a Start for each provider ready, Start with Codex runs the
// CLI with it and opens the agent
answers.push(1);
await waitFor("the first link wasn't asked", () => asked.length >= 1);
assert.equal(asked[0].type, "question");
assert.equal(asked[0].detail, "first prompt");
assert.equal(asked[0].parent, hidden, "the dialog isn't on the app's window");
assert.deepEqual(asked[0].buttons, ["Start with Claude", "Start with Codex", "Cancel"]);
assert.equal(asked[0].cancelId, 2);
await waitFor("the agent wasn't opened", () => opened.length === 1 || asked.length > 1);
assert.equal(asked.length, 1, `asked again: ${JSON.stringify(asked.slice(1).map((a) => a.detail))}`);
assert.equal(opened[0], "paseo://h/srv%2F1/agent/ag-1");
assert.deepEqual(
  cliCalls().map((c) => c.args),
  [
    [dir, "--no-sandbox", "provider", "ls", "--json"],
    [dir, "--no-sandbox", "run", "--no-wait", "--json", "--provider", "codex", "--", "first prompt"],
    [dir, "--no-sandbox", "daemon", "status", "--json"],
  ],
);
assert.ok(cliCalls().every((c) => c.cwd === tmp && c.cli === "1"), "the CLI ran elsewhere or as the app");

// A second instance's link: asked, main.js not told; Cancel starts nothing
global.secondArgv = null;
answers.push(2);
app.emit("second-instance", {}, ["/x/Paseo", dir, "agent://new?q=second"], "/cwd");
await waitFor("the second link wasn't asked", () => asked.length === 2);
assert.equal(asked[1].detail, "second");
await settle();
assert.equal(global.secondArgv, null, "main.js got a second instance with a link");
assert.deepEqual(cliCalls().slice(3).map((c) => c.args[2]), ["provider"], "Cancel ran the CLI");
assert.equal(opened.length, 1);

// An empty or too long prompt: an error, never asked
app.emit("second-instance", {}, ["/x/Paseo", "agent://new?q=%20"], "/cwd");
app.emit("second-instance", {}, ["/x/Paseo", "agent://new?q=" + "x".repeat(4001)], "/cwd");
await waitFor("no errors for bad prompts", () => asked.length === 4);
assert.deepEqual(asked.slice(2).map((a) => a.type), ["error", "error"]);
assert.equal(cliCalls().length, 4);

// No provider ready and enabled: an error, never asked
fs.writeFileSync(cliNone, "");
app.emit("second-instance", {}, ["/x/Paseo", "agent://new?q=none"], "/cwd");
await waitFor("no error without a provider", () => asked.length === 5);
assert.equal(asked[4].type, "error");
assert.match(asked[4].message, /no provider ready/);
assert.equal(cliCalls().length, 5, "ran more than provider ls");
fs.rmSync(cliNone);

// The CLI failing: its error shown, nothing opened
fs.writeFileSync(cliFail, "");
answers.push(0);
app.emit("second-instance", {}, ["/x/Paseo", "agent://new?q=third"], "/cwd");
await waitFor("no error for a failing CLI", () => asked.length === 7);
assert.equal(asked[5].type, "question");
assert.equal(asked[6].type, "error");
assert.equal(asked[6].detail, "paseo run failed: daemon not running");
assert.equal(opened.length, 1);

// A link as the CLI's argument, after --, and one of another path: main.js's as they are
app.emit("second-instance", {}, ["/x/Paseo", dir, "run", "--", "agent://new?q=x"], "/cwd");
assert.deepEqual(global.secondArgv, ["/x/Paseo", "run", "--", "agent://new?q=x"]);
app.emit("second-instance", {}, ["/x/Paseo", "agent://new/other?q=x"], "/cwd");
assert.deepEqual(global.secondArgv, ["/x/Paseo", "agent://new/other?q=x"]);
app.emit("second-instance", {}, ["/x/Paseo", "paseo://new?q=x"], "/cwd");
assert.deepEqual(global.secondArgv, ["/x/Paseo", "paseo://new?q=x"]);
await settle();
assert.equal(asked.length, 7, "asked for a link that isn't one");

// Notices: two on one connection queued into their agents in order, each wrapped; a malformed one (markup in the
// content, a session that isn't an agent ID, not JSON) never reaches the CLI
const agent = (n) => `${n}0000000-0000-4000-8000-000000000000`;
const before = cliCalls().length;
await new Promise((resolve, reject) => {
  const c = require("node:net").createConnection(notifySocket);
  c.on("error", reject).on("close", resolve);
  c.end(
    [
      { session: agent(1), server: "osticket-production", content: "Ticket 1 has a new message." },
      { session: agent(2), server: "osticket-production", content: "<b>markup</b>" },
      { session: "local_" + agent(3), server: "alarma", content: "x" },
    ]
      .map((n) => JSON.stringify(n))
      .concat(["not json", JSON.stringify({ session: agent(4), server: "alarma", content: "Alert 2 fired." })])
      .join("\n") + "\n",
  );
});
await waitFor("the notices weren't sent", () => cliCalls().length >= before + 2);
await settle();
const send = (n, server, content) =>
  [dir, "--no-sandbox", "send", "--no-wait", "--json", "--behavior", "queue", "--prompt",
    `<mcp-event server="${server}">\n${content}\n</mcp-event>`, "--", agent(n)];
assert.deepEqual(
  cliCalls().slice(before).map((c) => c.args).sort(),
  [send(1, "osticket-production", "Ticket 1 has a new message."), send(4, "alarma", "Alert 2 fired.")].sort(),
);

fs.rmSync(tmp, { recursive: true });
process.stdout.write = write;
console.log("paseo-app-root: ok");
})().catch((error) => {
  process.stdout.write = write;
  console.error(error);
  process.exit(1);
});
