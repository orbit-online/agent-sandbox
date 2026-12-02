// The app root the sandbox runs Paseo from (app.nix): its package.json names this file and the launcher's app ID as
// desktopName. Before Paseo's own main.js:
// - the ready line, the first time one of the app's windows is visible once its page loaded or when it's shown (as
//   Claude Desktop's asar hook has it: not ready-to-show, which skips a window shown at creation), through stdout's
//   write as it is at startup, whatever the app does to the console later. The launcher waits for it to end its splash
// - app.setDesktopName made a no-op: main.js sets "Paseo.desktop" on Linux whatever package.json says, which would
//   give every launcher's windows the app ID Paseo
// - a new-agent link, paseo://new?q=PROMPT, which Paseo has none of (its only link opens an agent that exists, and
//   main.js runs any other argument as its CLI): taken out of the command line, the first instance's and a second
//   one's, before main.js sees it, then once a window is up the user asked in a dialog that shows the whole prompt,
//   as a web page may hand the system any link. Start creates the agent through Paseo's own CLI on the running daemon
//   (`run --no-wait`, in the home) and opens it with Paseo's agent link, which main.js routes from open-url
"use strict";
const { app, dialog, BrowserWindow } = require("electron");
const childProcess = require("node:child_process");
const os = require("node:os");

const promptMax = 4000;
// The prompt of a new-agent link, or null for any other argument; "" for a link without one
function newAgentPrompt(arg) {
  let url;
  try {
    url = new URL(arg);
  } catch {
    return null;
  }
  if (url.protocol !== "paseo:" || url.hostname !== "new" || !["", "/"].includes(url.pathname)) return null;
  return url.searchParams.get("q") ?? "";
}
// argv without the new-agent links (up to a --, after which an argument is the CLI's), and their prompts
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

// Paseo's CLI, as main.js runs it for a command line of arguments: this executable on this app root
function cli(args) {
  return new Promise((resolve, reject) => {
    childProcess.execFile(
      process.argv[0],
      [__dirname, "--no-sandbox", ...args],
      { cwd: os.homedir(), env: { ...process.env, PASEO_DESKTOP_CLI: "1" }, maxBuffer: 1 << 20 },
      (error, stdout, stderr) => {
        if (error) reject(new Error(`paseo ${args[0]} failed: ${String(stderr).trim() || error.message}`));
        else resolve(stdout);
      },
    );
  });
}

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
  const { response } = await show({
    type: "question",
    title: "New agent",
    message: "Start a Paseo agent with this prompt?",
    detail: prompt,
    buttons: ["Start", "Cancel"],
    defaultId: 0,
    cancelId: 1,
  });
  if (response !== 0) return;
  try {
    const { agentId } = JSON.parse(await cli(["run", "--no-wait", "--json", "--", prompt]));
    const { serverId } = JSON.parse(await cli(["daemon", "status", "--json"]));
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
app.setDesktopName = () => {};
// A second instance's command line, which main.js reads as a packaged app's (desktop/src/main.ts, isDefaultApp false):
// this directory, the app root default_app runs, would be the first absolute directory in it, and the project to open
// whatever path came after. Without it a path after it opens, and a paseo:// link, which main.js finds anywhere, goes
// on as it does. A second instance with a new-agent link starts the agent and stops there: main.js would open a window
// for it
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
