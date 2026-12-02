// The Paseo app root's index.js (nix/home/paseo) against a fake Electron, in node: node paseo-app-root.js DIR, DIR
// holding index.js with its require of Paseo's main.js pointed at ./stub-main.js. Checks the ready line (once, only
// for a window visible once loaded or when shown), that main.js can't set the desktop name, that a second
// instance's command line reaches main.js without the app root, the rest kept, and new-agent links
// (paseo://new?q=PROMPT): out of the command line main.js gets, the first instance's and a second one's, asked only once
// a window is up, the agent started through a fake of Paseo's CLI (the executable index.js runs it as) on Start and
// opened through open-url, nothing on Cancel, an error for an empty or too long prompt and a failing CLI, and a link
// after -- (the CLI's argument) or of another path left alone
"use strict";
const assert = require("node:assert/strict");
const EventEmitter = require("node:events");
const Module = require("node:module");
const path = require("node:path");

const dir = path.resolve(process.argv[2]);
const fs = require("node:fs");
const os = require("node:os");

// Paseo's CLI as index.js runs it, process.argv[0]: logs its arguments, working directory and PASEO_DESKTOP_CLI, and
// answers run and daemon status as Paseo's does with --json; it fails while the file fail exists
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "paseo-app-root-"));
// The home the CLI runs in: the build's, /homeless-shelter, doesn't exist
process.env.HOME = tmp;
const cliLog = path.join(tmp, "cli.log");
const cliFail = path.join(tmp, "fail");
const fakeCli = path.join(tmp, "paseo-electron");
fs.writeFileSync(
  fakeCli,
  `#!${process.execPath}
const fs = require("node:fs");
const args = process.argv.slice(2);
fs.appendFileSync(${JSON.stringify(cliLog)}, JSON.stringify({ args, cwd: process.cwd(), cli: process.env.PASEO_DESKTOP_CLI }) + "\\n");
if (fs.existsSync(${JSON.stringify(cliFail)})) { process.stderr.write("daemon not running\\n"); process.exit(1); }
const rest = args.slice(2);
if (rest[0] === "run") console.log(JSON.stringify({ agentId: "ag-1", status: "created" }));
else if (rest[0] === "daemon") console.log(JSON.stringify({ serverId: "srv/1", localDaemon: "running" }));
else process.exit(2);
`,
  { mode: 0o755 },
);
const cliCalls = () => (fs.existsSync(cliLog) ? fs.readFileSync(cliLog, "utf8").trim().split("\n").filter(Boolean).map(JSON.parse) : []);

const app = new EventEmitter();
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

process.argv = [fakeCli, dir, "--no-sandbox", "paseo://new?q=first%20prompt", "paseo://new/other?q=x"];
require(path.join(dir, "index.js"));
assert.deepEqual(global.mainArgv, [fakeCli, dir, "--no-sandbox", "paseo://new/other?q=x"], "the link reached main.js");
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


// The first instance's link, asked once the window showed: Start runs the CLI and opens the agent
answers.push(0);
await waitFor("the first link wasn't asked", () => asked.length >= 1);
assert.equal(asked[0].type, "question");
assert.equal(asked[0].detail, "first prompt");
assert.equal(asked[0].parent, hidden, "the dialog isn't on the app's window");
await waitFor("the agent wasn't opened", () => opened.length === 1 || asked.length > 1);
assert.equal(asked.length, 1, `asked again: ${JSON.stringify(asked.slice(1).map((a) => a.detail))}`);
assert.equal(opened[0], "paseo://h/srv%2F1/agent/ag-1");
assert.deepEqual(
  cliCalls().map((c) => c.args),
  [
    [dir, "--no-sandbox", "run", "--no-wait", "--json", "--", "first prompt"],
    [dir, "--no-sandbox", "daemon", "status", "--json"],
  ],
);
assert.ok(cliCalls().every((c) => c.cwd === tmp && c.cli === "1"), "the CLI ran elsewhere or as the app");

// A second instance's link: asked, main.js not told; Cancel starts nothing
global.secondArgv = null;
answers.push(1);
app.emit("second-instance", {}, ["/x/Paseo", dir, "paseo://new?q=second"], "/cwd");
await waitFor("the second link wasn't asked", () => asked.length === 2);
assert.equal(asked[1].detail, "second");
await settle();
assert.equal(global.secondArgv, null, "main.js got a second instance with a link");
assert.equal(cliCalls().length, 2, "Cancel ran the CLI");
assert.equal(opened.length, 1);

// An empty or too long prompt: an error, never asked
app.emit("second-instance", {}, ["/x/Paseo", "paseo://new?q=%20"], "/cwd");
app.emit("second-instance", {}, ["/x/Paseo", "paseo://new?q=" + "x".repeat(4001)], "/cwd");
await waitFor("no errors for bad prompts", () => asked.length === 4);
assert.deepEqual(asked.slice(2).map((a) => a.type), ["error", "error"]);
assert.equal(cliCalls().length, 2);

// The CLI failing: its error shown, nothing opened
fs.writeFileSync(cliFail, "");
answers.push(0);
app.emit("second-instance", {}, ["/x/Paseo", "paseo://new?q=third"], "/cwd");
await waitFor("no error for a failing CLI", () => asked.length === 6);
assert.equal(asked[5].type, "error");
assert.match(asked[5].detail, /daemon not running/);
assert.equal(opened.length, 1);

// A link as the CLI's argument, after --, and one of another path: main.js's as they are
app.emit("second-instance", {}, ["/x/Paseo", dir, "run", "--", "paseo://new?q=x"], "/cwd");
assert.deepEqual(global.secondArgv, ["/x/Paseo", "run", "--", "paseo://new?q=x"]);
app.emit("second-instance", {}, ["/x/Paseo", "paseo://new/other?q=x"], "/cwd");
assert.deepEqual(global.secondArgv, ["/x/Paseo", "paseo://new/other?q=x"]);
await settle();
assert.equal(asked.length, 6, "asked for a link that isn't one");

fs.rmSync(tmp, { recursive: true });
process.stdout.write = write;
console.log("paseo-app-root: ok");
})().catch((error) => {
  process.stdout.write = write;
  console.error(error);
  process.exit(1);
});
