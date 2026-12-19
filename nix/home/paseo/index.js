"use strict";
const { app, dialog, BrowserWindow } = require("electron");
const childProcess = require("node:child_process");
const os = require("node:os");

const promptMax = 4000;
function newAgentPrompt(arg) {
  let url;
  try {
    url = new URL(arg);
  } catch {
    return null;
  }
  if (url.protocol !== "agent:" || url.hostname !== "new" || !["", "/"].includes(url.pathname)) return null;
  return url.searchParams.get("q") ?? "";
}
// After a --, every argument belongs to the CLI
function takeLinks(argv) {
  const rest = [];
  const prompts = [];
  let end = false;
  for (const arg of argv) {
    const prompt = end ? null : newAgentPrompt(arg);
    if (arg === "--") end = true;
    if (prompt === null) rest.push(arg);
    else prompts.push(prompt);
  }
  return { rest, prompts };
}

let windowUp;
const windowReady = new Promise((resolve) => (windowUp = resolve));

// main.js logs a line or two to stdout before it hands over to the CLI, so the JSON starts at the first line that opens
// with [ or {
function cli(args) {
  return new Promise((resolve, reject) => {
    childProcess.execFile(
      process.argv[0],
      [__dirname, "--no-sandbox", ...args],
      { cwd: os.homedir(), env: { ...process.env, PASEO_DESKTOP_CLI: "1" }, maxBuffer: 1 << 20 },
      (error, stdout, stderr) => {
        // The log lines of Chromium (the system bus it can't reach in the sandbox) are no error of the CLI
        const own = String(stderr)
          .split("\n")
          .filter((line) => !/^\[\d+:\d+\/[\d.]+:[A-Z]+:/.test(line))
          .join("\n")
          .trim();
        if (error) return reject(new Error(`paseo ${args[0]} failed: ${own || error.message}`));
        const out = String(stdout);
        const start = out.search(/^[[{]/m);
        try {
          if (start < 0) throw new Error("no JSON");
          resolve(JSON.parse(out.slice(start)));
        } catch (e) {
          reject(new Error(`paseo ${args[0]} gave no JSON (${e.message}): ${out.trim().slice(0, 300)}`));
        }
      },
    );
  });
}

// A web page may hand the system any link, so the user sees the whole prompt and picks the provider. The CLI has no
// default provider, and the last one picked in the app lives in the storage of its renderer.
async function newAgent(prompt) {
  await windowReady;
  const parent = BrowserWindow.getFocusedWindow() ?? BrowserWindow.getAllWindows()[0];
  const show = (options) => (parent ? dialog.showMessageBox(parent, options) : dialog.showMessageBox(options));
  if (!prompt.trim() || prompt.length > promptMax) {
    await show({
      type: "error",
      title: "New agent",
      message: "The link has no prompt Paseo can start an agent with.",
      detail: prompt.trim() ? `The prompt is longer than ${promptMax} characters.` : "Its prompt is empty.",
    });
    return;
  }
  let providers;
  try {
    providers = [].concat(await cli(["provider", "ls", "--json"]));
  } catch (error) {
    await show({ type: "error", title: "New agent", message: "Paseo couldn't list its providers.", detail: error.message });
    return;
  }
  providers = providers.filter((p) => p && typeof p.provider === "string" && p.status === "available" && p.enabled === "Enabled");
  if (!providers.length) {
    await show({
      type: "error",
      title: "New agent",
      message: "Paseo has no provider ready to start an agent with.",
      detail: "Enable a provider in Paseo's settings, then open the link again.",
    });
    return;
  }
  const { response } = await show({
    type: "question",
    title: "New agent",
    message: "Start a Paseo agent with this prompt?",
    detail: prompt,
    buttons: [...providers.map((p) => `Start with ${p.label || p.provider}`), "Cancel"],
    defaultId: 0,
    cancelId: providers.length,
  });
  if (response >= providers.length) return;
  try {
    const provider = providers[response].provider;
    const { agentId } = await cli(["run", "--no-wait", "--json", "--provider", provider, "--", prompt]);
    const { serverId } = await cli(["daemon", "status", "--json"]);
    if (!agentId || !serverId) throw new Error("Paseo's CLI gave no agent or server ID");
    const link = `paseo://h/${encodeURIComponent(serverId)}/agent/${encodeURIComponent(agentId)}`;
    app.emit("open-url", { preventDefault() {} }, link);
  } catch (error) {
    await show({ type: "error", title: "New agent", message: "Paseo couldn't start the agent.", detail: error.message });
  }
}
const newAgents = (prompts) => prompts.forEach((prompt) => newAgent(prompt).catch((e) => console.error(e)));

{
  const { rest, prompts } = takeLinks(process.argv);
  process.argv.splice(0, process.argv.length, ...rest);
  newAgents(prompts);
}
// Not ready-to-show, which skips a window shown at creation. Not gated on isLoading(): a frame still loading keeps it
// true at did-finish-load, and nothing asks again. Written through stdout.write as it is at startup, whatever the app
// does to the console later.
{
  const write = process.stdout.write.bind(process.stdout);
  let done = false;
  const ready = (win) => {
    if (done || win.isDestroyed() || !win.isVisible()) return;
    done = true;
    windowUp();
    write(@ready@ + "\n");
  };
  app.on("browser-window-created", (_event, win) => {
    win.webContents.once("did-finish-load", () => ready(win));
    win.on("show", () => ready(win));
  });
}
{
  const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
  const deliver = async (line) => {
    const { session, server, content } = JSON.parse(line);
    // The wrapper is the only markup of a notice, so the content may hold none
    if (typeof session !== "string" || !uuid.test(session) || typeof server !== "string" ||
      !/^[A-Za-z0-9_.-]{1,64}$/.test(server) || typeof content !== "string" || content.length > 2000 || /[<>]/.test(content))
      throw new Error("a malformed notice");
    const prompt = `<mcp-event server="${server}">\n${content}\n</mcp-event>`;
    await cli(["send", "--no-wait", "--json", "--behavior", "queue", "--prompt", prompt, "--", session]);
  };
  const path = process.env.AGENT_SANDBOX_NOTIFY;
  if (path)
    app.whenReady().then(() => {
      if (!app.hasSingleInstanceLock()) return;
      require("node:fs").rmSync(path, { force: true });
      require("node:net")
        .createServer((socket) =>
          require("node:readline")
            .createInterface({ input: socket, crlfDelay: Infinity })
            .on("line", (line) => deliver(line).catch((e) => console.warn(`[agent-sandbox] notify: ${e.message}`))),
        )
        .on("error", (e) => console.warn(`[agent-sandbox] notify: ${e.message}`))
        .listen(path)
        .unref();
    });
}
// main.js sets Paseo.desktop on Linux whatever package.json says, which would give every launcher the app ID Paseo
app.setDesktopName = () => {};
// main.js reads the command line of a second instance as that of a packaged app, where this directory, which
// default_app runs, would be the project to open. A new-agent link stops there: main.js would open a window for it.
{
  const on = app.on.bind(app);
  app.on = (event, listener) =>
    event === "second-instance"
      ? on(event, (e, argv, ...rest) => {
          const { rest: args, prompts } = takeLinks(argv.filter((a) => a !== __dirname));
          if (prompts.length) newAgents(prompts);
          else listener(e, args, ...rest);
        })
      : on(event, listener);
}
require(@main@);
