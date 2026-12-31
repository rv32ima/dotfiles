// OpenCode V2 plugin for luna's voice reminder + drift lint.
// Keeps all lint rules in luna-voice-lint (--opencode) so claude, agy, and opencode stay in sync.
import { execFile } from "node:child_process";

const LINT_BIN = "@LUNA_VOICE_LINT@";
const MARKER = "luna voice ";

function runLint(payload) {
  return new Promise((resolve) => {
    const child = execFile(
      LINT_BIN,
      ["--opencode"],
      { timeout: 5000, maxBuffer: 64 * 1024 },
      (err, stdout) => {
        if (err) return resolve("");
        resolve(String(stdout || "").trim());
      },
    );
    child.on("error", () => resolve(""));
    try {
      child.stdin.end(JSON.stringify(payload));
    } catch {
      resolve("");
    }
  });
}

function extractText(content) {
  if (typeof content === "string") return content.trim();
  if (!Array.isArray(content)) return "";
  return content
    .filter((part) => part && part.type === "text" && typeof part.text === "string")
    .map((part) => part.text)
    .join("\n")
    .trim();
}

function alreadyInjected(msg) {
  if (!msg || !Array.isArray(msg.content)) return false;
  return msg.content.some(
    (part) =>
      part &&
      part.type === "text" &&
      typeof part.text === "string" &&
      part.text.includes("<system-reminder>") &&
      part.text.includes(MARKER),
  );
}

export default {
  id: "luna.voice",
  async setup(ctx) {
    const sessions = new Map();

    await ctx.session.hook("context", async (event) => {
      const messages = event?.messages;
      if (!Array.isArray(messages) || messages.length === 0) return;

      const lastMsg = messages[messages.length - 1];
      if (!lastMsg || alreadyInjected(lastMsg)) return;

      const sid = String(event.sessionID || "default");
      let state = sessions.get(sid);
      if (!state) {
        state = { round: 0, lastLintedKey: "" };
        sessions.set(sid, state);
      }

      let assistantCount = 0;
      let lastAssistantText = "";
      for (const msg of messages) {
        if (msg && msg.role === "assistant") {
          assistantCount += 1;
          const t = extractText(msg.content);
          if (t) lastAssistantText = t;
        }
      }

      const key = `${assistantCount}:${lastAssistantText}`;
      const textToLint = key !== state.lastLintedKey ? lastAssistantText : "";
      state.lastLintedKey = key;

      if (lastMsg.role === "user") {
        state.round = 0;
        const note = await runLint({ mode: "turn", round: 0, text: textToLint });
        if (!note) return;
        const reminderPart = {
          type: "text",
          text: `<system-reminder>\n${note}\n</system-reminder>`,
        };
        if (Array.isArray(lastMsg.content)) {
          lastMsg.content = [...lastMsg.content, reminderPart];
        } else if (typeof lastMsg.content === "string") {
          lastMsg.content = [
            { type: "text", text: lastMsg.content },
            reminderPart,
          ];
        }
      } else {
        state.round += 1;
        const note = await runLint({ mode: "mid", round: state.round, text: textToLint });
        if (!note) return;
        messages.push({
          role: "user",
          content: [
            {
              type: "text",
              text: `<system-reminder>\n${note}\n</system-reminder>`,
            },
          ],
        });
      }
    });
  },
};
