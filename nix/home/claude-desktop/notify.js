"use strict";
const { randomUUID } = require("node:crypto");
const { homedir } = require("node:os");
const { app } = require("electron");

async function deliver(line) {
  const { session, server, content } = JSON.parse(line);
  // The wrapper is the only markup of a notice, so the content may hold none
  if (typeof session !== "string" || !/^local_[0-9a-f-]{36}$/.test(session) || typeof server !== "string" ||
    !/^[A-Za-z0-9_.-]{1,64}$/.test(server) || typeof content !== "string" || content.length > 2000 || /[<>]/.test(content))
    throw new Error("a malformed notice");
  const sessions = require("./@chunk@")@export@.claudeCodeSessionManager;
  const text = `<mcp-event server="${server}">\n${content}\n</mcp-event>`;
  const s = await sessions.getSession(session);
  if (s) {
    if (s.isArchived) sessions.unarchiveSession(session);
    // A turn as the app starts one for its CI monitor
    const send = () => sessions.sendMessage(session, text, undefined, {
      origin: { kind: "auto-continuation" },
      messageUuid: randomUUID(),
    });
    // A session without a process answers retryable, and the second send takes the cold-start path
    let r = await send();
    if (!r.delivered && r.retryable) r = await send();
    if (r.delivered) return;
    console.warn(`[agent-sandbox] notify: ${session} didn't take the notice (${r.reason}); starting a new session`);
  }
  await sessions.startSession({ cwd: s?.cwd ?? homedir(), title: `${server} event`, message: text });
}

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
