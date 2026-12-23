// Work types -> agent step chain. Same chains as src/workTypes.js.
// Open model: Muso is manager first in every chain (intake + distribution)
// and last (follow-up review before the owner's approval gate).
// Instinct (Telegram) only executes after approval — enforced in index.ts.
export const WORK_TYPES: Record<string, string[]> = {
  news: ["muso", "gemini", "chatgpt", "claude", "muso"],
  messages: ["muso", "gemini", "chatgpt", "claude", "muso"],
  emails: ["muso", "gemini", "chatgpt", "claude", "muso"],
  videos: ["muso", "chatgpt", "gemini", "instinct", "muso"],
  images: ["muso", "chatgpt", "gemini", "claude", "muso"],
};
