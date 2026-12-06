import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed." }, 405);

  try {
    const authorization = req.headers.get("Authorization");
    if (!authorization?.startsWith("Bearer ")) {
      return json({ error: "Sign in to Abyss first." }, 401);
    }

    const supabaseUrl = Deno.env.get("SUPABASE_URL");
    const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
    const openAiKey = Deno.env.get("OPENAI_API_KEY");
    if (!supabaseUrl || !anonKey) return json({ error: "Server authentication is not configured." }, 503);
    if (!openAiKey) return json({ error: "Abyss AI has not been configured by the owner yet." }, 503);

    // Validate the caller's Supabase session and check admin status server-side.
    const supabase = createClient(supabaseUrl, anonKey, {
      global: { headers: { Authorization: authorization } },
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { data: userData, error: userError } = await supabase.auth.getUser();
    if (userError || !userData.user) return json({ error: "Your Abyss session is invalid. Sign in again." }, 401);

    const { data: isAdmin, error: adminError } = await supabase.rpc("abyss_is_admin");
    if (adminError || isAdmin !== true) return json({ error: "Abyss AI is restricted to authorized administrators." }, 403);

    const body = await req.json().catch(() => null);
    if (!body || !Array.isArray(body.messages) || body.messages.length < 1 || body.messages.length > 20) {
      return json({ error: "Send between 1 and 20 chat messages." }, 400);
    }

    const messages = body.messages.map((item: unknown) => {
      if (!item || typeof item !== "object") throw new Error("Invalid message.");
      const message = item as { role?: unknown; content?: unknown };
      if (!["user", "assistant"].includes(String(message.role))) throw new Error("Invalid message role.");
      if (typeof message.content !== "string" || !message.content.trim() || message.content.length > 6000) {
        throw new Error("Messages must contain 1–6000 characters.");
      }
      return { role: message.role, content: message.content.trim() };
    });

    const openAiResponse = await fetch("https://api.openai.com/v1/responses", {
      method: "POST",
      headers: {
        "Authorization": `Bearer ${openAiKey}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        model: "gpt-4.1-mini",
        instructions: "You are Abyss AI, the assistant for the Abyss Launcher and Eaglercraft community. Be helpful, accurate, and concise. Never ask users to reveal API keys, passwords, or other secrets.",
        input: messages,
        max_output_tokens: 900,
      }),
    });

    const result = await openAiResponse.json().catch(() => ({}));
    if (!openAiResponse.ok) {
      const detail = typeof result?.error?.message === "string" ? result.error.message : "The AI provider returned an error.";
      return json({ error: detail }, openAiResponse.status === 429 ? 429 : 502);
    }

    const reply = typeof result.output_text === "string"
      ? result.output_text
      : (result.output ?? []).flatMap((item: { content?: Array<{ text?: string }> }) =>
          (item.content ?? []).map((part) => part.text ?? "")
        ).join("\n").trim();

    if (!reply) return json({ error: "The AI provider returned an empty response." }, 502);
    return json({ reply });
  } catch (error) {
    const message = error instanceof Error ? error.message : "Unexpected server error.";
    return json({ error: message }, 400);
  }
});
