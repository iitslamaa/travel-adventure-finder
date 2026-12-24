import { createClient } from "npm:@supabase/supabase-js@2";

function env(name: string): string {
  const value = Deno.env.get(name);
  if (!value) throw new Error(`Missing ${name}`);
  return value;
}
const b64url = (bytes: Uint8Array) =>
  btoa(String.fromCharCode(...bytes)).replace(/=/g, "").replace(/\+/g, "-").replace(/\//g, "_");
const utf8 = (text: string) => b64url(new TextEncoder().encode(text));

async function apnsJWT() {
  const der = Uint8Array.from(atob(env("APNS_PRIVATE_KEY").replace(/-----[^-]+-----|\s/g, "")), c => c.charCodeAt(0));
  const key = await crypto.subtle.importKey("pkcs8", der, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const unsigned = utf8(JSON.stringify({ alg: "ES256", kid: env("APNS_KEY_ID") })) + "." +
    utf8(JSON.stringify({ iss: env("APNS_TEAM_ID"), iat: Math.floor(Date.now() / 1000) }));
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(unsigned));
  return unsigned + "." + b64url(new Uint8Array(sig));
}

Deno.serve(async (request) => {
  const bearer = request.headers.get("authorization")?.match(/^Bearer ([a-f0-9]{64})$/);
  if (request.method !== "POST" || !bearer) {
    return new Response("Unauthorized", { status: 401 });
  }
  try {
    const db = createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"));
    const { data: authorized, error: authError } = await db.rpc("authorize_trip_expense_push_worker", { p_secret: bearer[1] });
    if (authError) throw new Error("Worker authorization unavailable");
    if (!authorized) return new Response("Unauthorized", { status: 401 });
    const jwt = await apnsJWT();
    const topic = env("APNS_TOPIC");
    // Sandbox-only topic keys must never be used against production APNs.
    const environment = env("APNS_ENVIRONMENT");
    if (environment !== "sandbox" && environment !== "production") throw new Error("Invalid APNS_ENVIRONMENT");
    const { data: events, error } = await db.rpc("claim_trip_expense_push_events", { p_limit: 30 });
    if (error) throw error;
    let sent = 0;
    for (const event of events ?? []) {
      // Re-check trip membership in case a participant has since been removed.
      const { data: membership, error: membershipError } = await db.from("user_trip_plans")
        .select("trip_id").eq("user_id", event.recipient_id).eq("trip_id", event.trip_id).maybeSingle();
      if (membershipError) throw membershipError;
      const { data: devices, error: deviceError } = await db.from("trip_expense_push_devices")
        .select("token,environment").eq("user_id", event.recipient_id).eq("environment", environment);
      if (deviceError) throw deviceError;
      let retry = false;
      for (const device of membership ? devices ?? [] : []) {
        // Successfully delivered devices are not resent when another device fails.
        const { data: existing, error: existingError } = await db.from("trip_expense_push_deliveries")
          .select("event_id").eq("event_id", event.id).eq("token", device.token).maybeSingle();
        if (existingError) throw existingError;
        if (existing) continue;
        const host = device.environment === "sandbox" ? "api.sandbox.push.apple.com" : "api.push.apple.com";
        let response: Response;
        try {
          response = await fetch(`https://${host}/3/device/${device.token}`, {
            method: "POST",
            headers: {
              authorization: `bearer ${jwt}`,
              "apns-topic": topic,
              "apns-push-type": "alert",
              "apns-priority": "10",
              "apns-collapse-id": event.id,
              "content-type": "application/json",
            },
            body: JSON.stringify({
              aps: { alert: { title: "New group expense", body: event.message }, sound: "default", "mutable-content": 1, "thread-id": event.trip_id },
              trip_id: event.trip_id, expense_id: event.expense_id, actor_avatar_url: event.avatar_url,
            }),
            signal: AbortSignal.timeout(8000),
          });
        } catch {
          retry = true;
          continue;
        }
        const result = response.ok ? {} : await response.json().catch(() => ({}));
        if (response.ok || response.status === 410 || result.reason === "BadDeviceToken" || result.reason === "DeviceTokenNotForTopic") {
          if (!response.ok) {
            // A device token may have been transferred to another user; scope deletion.
            const { error } = await db.from("trip_expense_push_devices").delete().eq("token", device.token).eq("user_id", event.recipient_id);
            if (error) throw error;
          }
          const { error } = await db.from("trip_expense_push_deliveries").upsert({ event_id: event.id, token: device.token });
          if (error) throw error;
          if (response.ok) sent++;
        } else {
          retry = true;
          console.error("APNs rejected notification", response.status, result.reason);
        }
      }
      if (!retry) {
        const { error } = await db.from("trip_expense_push_events").update({ delivered_at: new Date().toISOString() }).eq("id", event.id);
        if (error) throw error;
      }
    }
    return Response.json({ sent });
  } catch (error) {
    console.error("Trip notification worker failed", error instanceof Error ? error.message : "Unknown error");
    return new Response("Dispatch failed", { status: 500 });
  }
});
