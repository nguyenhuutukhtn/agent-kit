import type { PluginIcon } from "@getpaseo/plugin/client";

const svg = (body: string, width = 2): PluginIcon => ({ svg: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="${width}" stroke-linecap="round" stroke-linejoin="round">${body}</svg>` });
export const ICON = {
  chat: svg('<path d="M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z"/>'),
  alert: svg('<path d="M12 8v5"/><path d="M12 16.5v.5"/><circle cx="12" cy="12" r="9"/>', 2.2),
  warn: svg('<path d="M12 3l9.5 17h-19z"/><path d="M12 10v4"/><path d="M12 17.5v.5"/>', 2.2),
  check: svg('<path d="M5 12.5l4.5 4.5L19 7.5"/>', 2.4),
  cross: svg('<path d="M7 7l10 10"/><path d="M17 7L7 17"/>', 2.4),
  running: svg('<circle cx="12" cy="12" r="9"/><circle cx="12" cy="12" r="3.5" fill="currentColor"/>'),
  skip: svg('<circle cx="12" cy="12" r="9"/><path d="M5.6 18.4L18.4 5.6"/>'),
  chevron: svg('<path d="M9 6l6 6-6 6"/>'),
  refresh: svg('<path d="M21 12a9 9 0 1 1-2.64-6.36"/><path d="M21 3v6h-6"/>'),
  info: svg('<circle cx="12" cy="12" r="9"/><path d="M12 11v5"/><path d="M12 7.5v.5"/>'),
  offline: svg('<path d="M2 8.5a15 15 0 0 1 20 0"/><path d="M5.5 12a10 10 0 0 1 13 0"/><path d="M12 19.5v.5"/><path d="M3 3l18 18"/>'),
};
export const KIND_ICON = { running: ICON.running, "needs-answer": ICON.chat, "needs-pm": ICON.alert, ready: ICON.check, failed: ICON.cross } as const;
