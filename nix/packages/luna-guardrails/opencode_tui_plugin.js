// OpenCode TUI companion for luna-guardrails.
// Shows a toast with the permission reason set by permission.evaluate hooks,
// since the TUI prompt itself doesn't render Permission.Request.message yet
// (opencode issue #67437).
import { Plugin } from "@opencode/plugin/tui";

function permissionMessage(event) {
  const data = event?.data ?? event?.properties ?? event;
  const message = data && typeof data === "object" ? data.message : undefined;
  return typeof message === "string" ? message.trim() : "";
}

export default Plugin.define({
  id: "luna.guardrails.tui",
  setup(context) {
    const stop = context.data.on("permission.asked", (event) => {
      const message = permissionMessage(event);
      if (!message) return;
      context.ui.toast.show({ message });
    });
    return () => {
      stop?.();
    };
  },
});

export { permissionMessage };
