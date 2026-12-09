// =============================================================================
// Edge Function: send-push
// =============================================================================
// Delivers a push notification to a user's device via the Expo Push API.
// Looks up the stored Expo push token from the profile and forwards the
// message. Invoked internally by dispatch-ride and ride state-transition hooks.
// =============================================================================

import { createClient } from "jsr:@supabase/supabase-js@2";

const EXPO_PUSH_URL = "https://exp.host/--/api/v2/push/send";

interface PushBody {
  user_id: string;
  title: string;
  body: string;
  data?: Record<string, unknown>;
}

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  if (!isServiceCall(req)) return json({ error: "Forbidden" }, 403);

  const admin = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
    { auth: { persistSession: false } },
  );

  let body: PushBody;
  try {
    body = (await req.json()) as PushBody;
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }
  if (!body.user_id || typeof body.title !== "string" || typeof body.body !== "string") {
    return json({ error: "user_id, title and body required" }, 400);
  }

  const { data: profile } = await admin
    .from("profiles")
    .select("push_token")
    .eq("id", body.user_id)
    .single();

  if (!profile?.push_token) return json({ skipped: "no push token" });

  const message = {
    to: profile.push_token,
    sound: "default",
    title: body.title.slice(0, 120),
    body: body.body.slice(0, 500),
    data: body.data ?? {},
    priority: "high",
    channelId: "rides",
  };

  const res = await fetch(EXPO_PUSH_URL, {
    method: "POST",
    headers: {
      Accept: "application/json",
      "Content-Type": "application/json",
    },
    body: JSON.stringify(message),
  });

  const result = await res.json();
  return json({ delivered: res.ok, expo: result }, res.ok ? 200 : 502);
});

// These functions run with the service role and are deployed with
// verify_jwt = false, so without this check anyone on the internet could call
// them. Only a caller that presents the service role key is let through.
function isServiceCall(req: Request): boolean {
  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  const header = req.headers.get("Authorization") ?? "";
  const token = header.startsWith("Bearer ") ? header.slice(7) : "";
  if (!key || token.length !== key.length) return false;
  let diff = 0;
  for (let i = 0; i < key.length; i++) diff |= key.charCodeAt(i) ^ token.charCodeAt(i);
  return diff === 0;
}

function json(payload: unknown, status = 200): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}
