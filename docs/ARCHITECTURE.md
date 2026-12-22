# Architecture
APK/Web -> Server intermediary -> ChatGPT/Gemini/Claude APIs (keys server env only), Telegram bridge to Instinct, Muso manager. Approval gate: tasks start pending_approval; no send/publish/execute before approve. Work types: news, messages, emails, videos, images. Accounts per user; agent names editable per user.
