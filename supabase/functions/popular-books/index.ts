// Supabase Edge Function: popular-books
//
// GET  /functions/v1/popular-books
// ->   200 { "books": [ { "title", "author", "borrow_count" }, ... ] }   (top 3, most borrowed first)
// ->   4xx/5xx { "error": "..." } on failure (never an unhandled crash)
//
// Loan history is private (RLS: only the borrower can read their own loans),
// so the anon key would see zero loans. This function runs on the server and
// uses the service role key, which Supabase injects as an environment
// variable. The key never leaves the server; only aggregated counts (no
// member data) are returned to the caller.

import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, OPTIONS",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS_HEADERS, "Content-Type": "application/json; charset=utf-8" },
  });
}

type LoanRow = {
  book_id: string;
  books: { title: string; author: string } | null;
};

Deno.serve(async (req: Request) => {
  // Browser preflight (index.html is opened from file://, so it is cross-origin)
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: CORS_HEADERS });
  }

  if (req.method !== "GET") {
    return json({ error: `Method ${req.method} not allowed. Use GET.` }, 405);
  }

  try {
    const url = Deno.env.get("SUPABASE_URL");
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    if (!url || !serviceKey) {
      console.error("popular-books: missing SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY");
      return json({ error: "Server is not configured correctly." }, 500);
    }

    const supabase = createClient(url, serviceKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });

    // Every loan ever made counts as one borrow (returned or not).
    const { data, error } = await supabase
      .from("loans")
      .select("book_id, books(title, author)")
      .returns<LoanRow[]>();

    if (error) {
      console.error("popular-books: database error", error);
      return json({ error: "Could not load loan data." }, 502);
    }

    const counts = new Map<string, { title: string; author: string; borrow_count: number }>();
    for (const row of data ?? []) {
      if (!row.books) continue; // book deleted / not visible: skip rather than crash
      const entry = counts.get(row.book_id) ??
        { title: row.books.title, author: row.books.author, borrow_count: 0 };
      entry.borrow_count += 1;
      counts.set(row.book_id, entry);
    }

    // Most borrowed first; ties broken alphabetically by title so the
    // result is stable between calls.
    const top3 = [...counts.values()]
      .sort((a, b) => b.borrow_count - a.borrow_count || a.title.localeCompare(b.title))
      .slice(0, 3);

    return json({ books: top3, generated_at: new Date().toISOString() });
  } catch (err) {
    console.error("popular-books: unexpected error", err);
    return json({ error: "Unexpected server error." }, 500);
  }
});
