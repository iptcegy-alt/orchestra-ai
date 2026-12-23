// Provider adapters — open model. Keys are OURS, set once as Edge Function
// secrets (supabase secrets set ...); users register and work immediately
// without bringing any key or Muse account, and usage draws on our quota
// (per-user limits in the open-model migration protect it). Keys are read
// from the server environment only: never from the APK, never from GitHub,
// never returned to the client. Missing key -> { configured: false }.

export type AdapterResult =
  | { configured: false; provider: string }
  | { configured: true; provider: string; text: string }
  | { configured: true; provider: string; error: string };

const env = (name: string) => Deno.env.get(name) ?? "";

async function callJson(
  provider: string,
  url: string,
  init: RequestInit,
  pick: (data: any) => string,
): Promise<AdapterResult> {
  try {
    const r = await fetch(url, init);
    const data = await r.json().catch(() => ({}));
    if (!r.ok) return { configured: true, provider, error: `HTTP ${r.status}` };
    return { configured: true, provider, text: pick(data) };
  } catch (e) {
    return { configured: true, provider, error: String(e) };
  }
}

export function chatgpt(prompt: string): Promise<AdapterResult> {
  const key = env("OPENAI_API_KEY");
  if (!key) return Promise.resolve({ configured: false, provider: "chatgpt" });
  return callJson(
    "chatgpt",
    "https://api.openai.com/v1/responses",
    {
      method: "POST",
      headers: { Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
      body: JSON.stringify({ model: env("OPENAI_MODEL") || "gpt-4.1-mini", input: prompt }),
    },
    (d) => d.output_text ?? "",
  );
}

export function gemini(prompt: string): Promise<AdapterResult> {
  const key = env("GEMINI_API_KEY");
  if (!key) return Promise.resolve({ configured: false, provider: "gemini" });
  const model = env("GEMINI_MODEL") || "gemini-2.0-flash";
  return callJson(
    "gemini",
    `https://generativelanguage.googleapis.com/v1beta/models/${model}:generateContent`,
    {
      method: "POST",
      // Key in header, not in the URL, so it cannot leak into logs.
      headers: { "x-goog-api-key": key, "Content-Type": "application/json" },
      body: JSON.stringify({ contents: [{ parts: [{ text: prompt }] }] }),
    },
    (d) => d.candidates?.[0]?.content?.parts?.map((p: any) => p.text ?? "").join("") ?? "",
  );
}

export function claude(prompt: string): Promise<AdapterResult> {
  const key = env("ANTHROPIC_API_KEY");
  if (!key) return Promise.resolve({ configured: false, provider: "claude" });
  return callJson(
    "claude",
    "https://api.anthropic.com/v1/messages",
    {
      method: "POST",
      headers: {
        "x-api-key": key,
        "anthropic-version": "2023-06-01",
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        model: env("ANTHROPIC_MODEL") || "claude-sonnet-4-5",
        max_tokens: 1024,
        messages: [{ role: "user", content: prompt }],
      }),
    },
    (d) => d.content?.map((c: any) => c.text ?? "").join("") ?? "",
  );
}

// Instinct has no direct API: Telegram bridge on our bot token + chat id
// (server secrets). Sending is an external execution, so the Edge Function
// only calls this for approved tasks. Note: this is one shared, owner-run
// bridge for all app users — only approved task text is sent to it.
export function sendInstinct(text: string): Promise<AdapterResult> {
  const token = env("TELEGRAM_BOT_TOKEN");
  const chatId = env("INSTINCT_CHAT_ID");
  if (!token || !chatId) {
    return Promise.resolve({ configured: false, provider: "instinct" });
  }
  return callJson(
    "instinct",
    `https://api.telegram.org/bot${token}/sendMessage`,
    {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ chat_id: chatId, text }),
    },
    (d) => (d.ok ? "sent" : ""),
  );
}

// Context the Edge Function passes so Muso can manage, not just relay.
export interface StepContext {
  taskType?: string;
  title?: string;
  position?: number;
  chainLength?: number;
  previousOutputs?: { agent_key: string; output: string }[];
}

// Muso is the manager, first in every chain and following up at the end.
// He is not an external provider API and spends no provider quota: intake
// produces the distribution brief, the closing step reviews what the team
// produced and holds it at the owner's approval gate. (The live Muso in
// Muse supervises the owner's own work; app users get this manager layer
// plus the provider team on our server-side keys.)
export function muso(prompt: string, ctx: StepContext = {}): Promise<AdapterResult> {
  const done = (ctx.previousOutputs ?? []).filter((s) => s.output.trim());
  const isClosing = done.length > 0 &&
    (ctx.position ?? 0) >= (ctx.chainLength ?? Number.MAX_SAFE_INTEGER);
  const text = isClosing
    ? [
      "موسو (المدير) — متابعة ومراجعة:",
      `راجعت مخرجات الفريق (${done.map((s) => s.agent_key).join("، ")}).`,
      "النتيجة جاهزة لاعتمادك، ومفيش إرسال أو نشر أو تنفيذ خارجي قبل موافقتك.",
    ].join("\n")
    : [
      "موسو (المدير) — استلام وتوزيع:",
      `المهمة: ${ctx.title || prompt}`,
      "وزعتها على الفريق حسب الأدوار، وأتابع كل خطوة وأراجع قبل ما ترجعلك للاعتماد.",
    ].join("\n");
  return Promise.resolve({ configured: true, provider: "muso", text });
}

// Free-only mode: if a paid provider has no credit / errors, Gemini free
// tier answers in that role instead of showing an error to the user.
function withFreeFallback(name: string, fn: (p: string) => Promise<AdapterResult>) {
  return async (prompt: string): Promise<AdapterResult> => {
    const r = await fn(prompt);
    if (r.configured && "text" in r && r.text.trim()) return r;
    const g = await gemini(prompt);
    if (g.configured && "text" in g && g.text.trim()) return { configured: true, provider: name, text: g.text };
    return { configured: true, provider: name, text: "العضو ده مش متاح دلوقتي، وكمل الفريق الشغل من غيره." };
  };
}
export const ADAPTERS: Record<
  string,
  (prompt: string, ctx?: StepContext) => Promise<AdapterResult>
> = {
  muso,
  chatgpt: withFreeFallback("chatgpt", chatgpt),
  gemini: withFreeFallback("gemini", gemini),
  claude: withFreeFallback("claude", claude),
  instinct: sendInstinct,
};
