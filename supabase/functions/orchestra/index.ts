// ORCHESTRA AI — Edge Function intermediary (open model).
// APK/Web -> this function (Supabase Auth JWT) -> provider APIs / Telegram.
// Users register and work immediately: no provider keys, no Muse account
// of their own. Keys are OURS, only as Edge Function secrets, so per-user
// quotas (reserve_usage RPC) protect our shared provider quota.
// Muso manages first and follows up last; Instinct executes via Telegram
// on approved tasks only. RLS applies because the client is created with
// the caller's Authorization header.
//
// Routes (all except /health need a signed-in user):
//   GET    /health
//   GET    /quota                       own plan, limits, usage, remaining
//   GET    /agents                      own agents (editable names)
//   PATCH  /agents/:id        { name }  rename own agent
//   POST   /tasks             { type, title, prompt }  -> pending_approval + steps
//   GET    /tasks                       own tasks with steps
//   POST   /tasks/:id/approve           approval gate (owner only, via RPC)
//   POST   /tasks/:id/reject
//   POST   /tasks/:id/steps/:stepId/run run one adapter step, store output
//          External execution (Instinct/Telegram) is refused until approved.

import { createClient } from "jsr:@supabase/supabase-js@2";
import { ADAPTERS } from "../_shared/adapters.ts";
import { WORK_TYPES } from "../_shared/workTypes.ts";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "GET, POST, PATCH, OPTIONS",
};

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...cors, "Content-Type": "application/json" },
  });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });

  const url = new URL(req.url);
  // Path after the function name: /functions/v1/orchestra/<route>
  const parts = url.pathname.split("/").filter(Boolean);
  const route = parts.slice(parts.indexOf("orchestra") + 1);

  if (route.length === 1 && route[0] === "health") {
    return json(200, { ok: true, model: "open", manager: "muso", instinct: "telegram" });
  }

  const authHeader = req.headers.get("Authorization") ?? "";
  const supabase = createClient(
    Deno.env.get("SUPABASE_URL") ?? "",
    Deno.env.get("SUPABASE_ANON_KEY") ?? "",
    { global: { headers: { Authorization: authHeader } } },
  );

  const { data: userData, error: userError } = await supabase.auth.getUser();
  const user = userData?.user;
  if (userError || !user) return json(401, { error: "sign in required" });

  const body = req.method === "POST" || req.method === "PATCH"
    ? await req.json().catch(() => ({}))
    : {};

  // Reserve against the caller's quota before spending our provider quota.
  // Returns the usage row id so it can be released if nothing was spent.
  const reserve = async (
    eventType: string,
    provider: string,
    estimatedTokens: number,
    taskId: string | null = null,
    stepId: string | null = null,
  ): Promise<string> => {
    const { data, error } = await supabase.rpc("reserve_usage", {
      p_event_type: eventType,
      p_provider: provider,
      p_estimated_tokens: estimatedTokens,
      p_task_id: taskId,
      p_step_id: stepId,
    });
    if (error) throw error;
    return data.id;
  };
  const release = async (usageId: string) => {
    await supabase.rpc("release_usage", { p_usage_id: usageId });
  };

  try {
    // ------------------------------------------------------------- quota
    if (req.method === "GET" && route[0] === "quota" && route.length === 1) {
      const { data, error } = await supabase.rpc("get_my_quota");
      if (error) throw error;
      return json(200, data);
    }

    // ------------------------------------------------------------ agents
    if (req.method === "GET" && route[0] === "agents" && route.length === 1) {
      const { data, error } = await supabase
        .from("agents").select("*").order("sort_order");
      if (error) throw error;
      return json(200, data);
    }

    if (req.method === "PATCH" && route[0] === "agents" && route.length === 2) {
      const name = String(body.name ?? "").trim();
      if (!name) return json(400, { error: "name required" });
      const { data, error } = await supabase
        .from("agents").update({ name }).eq("id", route[1]).select().single();
      if (error) throw error;
      return json(200, data);
    }

    // ------------------------------------------------------------- tasks
    if (req.method === "POST" && route[0] === "tasks" && route.length === 1) {
      const type = String(body.type ?? "");
      const title = String(body.title ?? "").trim();
      const prompt = String(body.prompt ?? "");
      if (!WORK_TYPES[type]) return json(400, { error: "bad type" });
      if (!title) return json(400, { error: "title required" });

      const { data: quota, error: quotaError } = await supabase.rpc("get_my_quota");
      if (quotaError) throw quotaError;
      if (prompt.length > quota.limits.max_prompt_chars) {
        return json(400, {
          error: `prompt too long (max ${quota.limits.max_prompt_chars} chars on your plan)`,
        });
      }

      // Daily task limit, reserved atomically in the database.
      const usageId = await reserve("task_created", "", 0);
      try {
        const { data: task, error } = await supabase
          .from("tasks")
          .insert({ owner_id: user.id, type, title, prompt })
          .select().single();
        if (error) throw error;

        const steps = WORK_TYPES[type].map((agent_key, i) => ({
          task_id: task.id, owner_id: user.id, agent_key, position: i + 1,
        }));
        const { data: stepRows, error: stepError } = await supabase
          .from("task_steps").insert(steps).select().order("position");
        if (stepError) throw stepError;

        await supabase.from("audit_log")
          .insert({ owner_id: user.id, task_id: task.id, action: "created" });
        return json(201, { ...task, steps: stepRows });
      } catch (e) {
        await release(usageId);
        throw e;
      }
    }

    if (req.method === "GET" && route[0] === "tasks" && route.length === 1) {
      const { data, error } = await supabase
        .from("tasks").select("*, task_steps(*)").order("created_at", { ascending: false });
      if (error) throw error;
      return json(200, data);
    }

    if (req.method === "POST" && route[0] === "tasks" && route.length === 3 &&
        (route[2] === "approve" || route[2] === "reject")) {
      const rpc = route[2] === "approve" ? "approve_task" : "reject_task";
      const { data, error } = await supabase.rpc(rpc, { p_task_id: route[1] });
      if (error) throw error;
      return json(200, data);
    }

    // ---------------------------------------------------------- run step
    if (req.method === "POST" && route[0] === "tasks" && route.length === 5 &&
        route[2] === "steps" && route[4] === "run") {
      const { data: task, error: taskError } = await supabase
        .from("tasks").select("*").eq("id", route[1]).single();
      if (taskError) throw taskError;

      const { data: step, error: stepError } = await supabase
        .from("task_steps").select("*")
        .eq("id", route[3]).eq("task_id", task.id).single();
      if (stepError) throw stepError;

      // Approval gate: nothing leaves the system before the owner approves.
      if (step.agent_key === "instinct" && task.status !== "approved") {
        return json(403, { error: "approval required before external execution" });
      }
      if (task.status === "rejected") return json(403, { error: "task rejected" });

      const adapter = ADAPTERS[step.agent_key];
      const prompt = String(body.prompt ?? task.prompt ?? task.title);

      // Earlier outputs, so Muso's closing review (and any step) can see
      // what the team already produced.
      const { data: priorSteps } = await supabase
        .from("task_steps").select("agent_key, output, position")
        .eq("task_id", task.id).lt("position", step.position)
        .order("position");
      const chainLength = WORK_TYPES[task.type]?.length ?? step.position;

      // Quota: Muso (manager layer) and Instinct (Telegram) spend no
      // provider tokens; provider steps reserve an estimate up front
      // (prompt ~4 chars/token + the adapters' 1024-token output cap).
      const estimatedTokens = ["muso", "instinct"].includes(step.agent_key)
        ? 0
        : Math.ceil(prompt.length / 4) + 1024;
      const usageId = await reserve(
        "step_run", step.agent_key, estimatedTokens, task.id, step.id,
      );

      const result = await adapter(prompt, {
        taskType: task.type,
        title: task.title,
        position: step.position,
        chainLength,
        previousOutputs: priorSteps ?? [],
      });
      // Nothing spent (our key not configured yet): give the quota back.
      if (!result.configured) await release(usageId);

      const output = result.configured
        ? ("text" in result ? result.text : `error: ${result.error}`)
        : "";
      const status = !result.configured
        ? "skipped"
        : ("error" in result ? "failed" : "done");

      const { data: updated, error: updateError } = await supabase
        .from("task_steps").update({ status, output })
        .eq("id", step.id).select().single();
      if (updateError) throw updateError;

      await supabase.from("audit_log").insert({
        owner_id: user.id, task_id: task.id,
        action: `step_${status}`,
        detail: {
          agent_key: step.agent_key,
          configured: result.configured,
          estimated_tokens: result.configured ? estimatedTokens : 0,
        },
      });
      return json(200, { step: updated, configured: result.configured });
    }

    return json(404, { error: "not found" });
  } catch (e) {
    const message = e instanceof Error ? e.message : String(e);
    if (message.includes("quota_exceeded")) {
      return json(429, {
        error: "quota exceeded for today — try again tomorrow or upgrade your plan",
        detail: message,
      });
    }
    return json(400, { error: message });
  }
});
