// OpenCode V2 plugin for luna's voice reminder + drift lint.
// Keeps all lint rules in luna-voice-lint (--opencode) so claude, agy, and opencode stay in sync.
import { execFile } from "node:child_process";

const LINT_BIN = "@LUNA_VOICE_LINT@";
const MARKER = "luna voice ";
const MAX_SESSIONS = 256;

let loggedLintError = false;

function runLint(payload) {
  return new Promise((resolve) => {
    const child = execFile(
      LINT_BIN,
      ["--opencode"],
      { timeout: 5000, maxBuffer: 64 * 1024 },
      (err, stdout, stderr) => {
        if (err) {
          if (!loggedLintError) {
            loggedLintError = true;
            console.error("[luna.voice] lint failed:", err.message, String(stderr || "").trim());
          }
          return resolve("");
        }
        loggedLintError = false;
        resolve(String(stdout || "").trim());
      },
    );
    child.on("error", (err) => {
      if (!loggedLintError) {
        loggedLintError = true;
        console.error("[luna.voice] spawn failed:", err.message);
      }
      resolve("");
    });
    try {
      child.stdin.end(JSON.stringify(payload));
    } catch (err) {
      if (!loggedLintError) {
        loggedLintError = true;
        console.error("[luna.voice] stdin write failed:", err?.message || err);
      }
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
  if (!msg || msg.role !== "system" || !Array.isArray(msg.content)) return false;
  return msg.content.some(
    (part) => part && part.type === "text" && typeof part.text === "string" && part.text.includes(MARKER),
  );
}

function touchSession(sessions, sid) {
  let state = sessions.get(sid);
  if (state) {
    // refresh recency for LRU eviction
    sessions.delete(sid);
  } else {
    state = { round: 0, lastLintedKey: "" };
    if (sessions.size >= MAX_SESSIONS) {
      const oldest = sessions.keys().next().value;
      if (oldest !== undefined) sessions.delete(oldest);
    }
  }
  sessions.set(sid, state);
  return state;
}

export default {
  id: "luna.voice",
  async setup(ctx) {
    const sessions = new Map();

    await ctx.session.hook("context", async (event) => {
      const messages = event?.messages;
      if (!Array.isArray(messages) || messages.length === 0) return;

      // Scan backwards past any trailing role:"system" updates (from OpenCode or other plugins)
      // so we both catch retries even if another plugin appended after us and still see the real
      // preceding turn role (user vs tool/assistant).
      let idx = messages.length - 1;
      while (idx >= 0 && messages[idx]?.role === "system") {
        if (alreadyInjected(messages[idx])) return;
        idx -= 1;
      }
      if (idx < 0) return;
      const lastNonSystem = messages[idx];

      const sid = String(event.sessionID || "default");
      const state = touchSession(sessions, sid);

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

      let note = "";
      if (lastNonSystem.role === "user") {
        state.round = 0;
        note = await runLint({ mode: "turn", round: 0, text: textToLint });
      } else {
        state.round += 1;
        note = await runLint({ mode: "mid", round: state.round, text: textToLint });
      }
      if (!note) return;

      // OpenCode v2 lowers trailing role:"system" messages cleanly across every provider
      // (Anthropic merges into user/tool turn, Gemini separates from functionResponse, OpenAI/DeepSeek native).
      messages.push({
        role: "system",
        content: [{ type: "text", text: note }],
      });
    });
  },
};
