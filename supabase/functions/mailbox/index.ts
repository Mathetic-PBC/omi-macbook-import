// The mailbox between the phone and the Mac.
//
// One function, one POST, a JSON body with a `do` field. The caller proves
// who it is with `x-mailbox-token`, a value both devices derive from the
// pairing code; the project stores only its SHA-256. The token opens the
// mailbox. It does not open what is in it: items and notes are encrypted on
// the device with a different key derived from the same code.
//
// A project holds one mailbox. The first `open` makes it; after that a new
// token is accepted only from a caller who also holds the old one.

import { createClient } from "jsr:@supabase/supabase-js@2";

const bucket = "mailbox";
const db = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  { auth: { persistSession: false, autoRefreshToken: false } },
);

class Refusal extends Error {
  constructor(public status: number, message: string) {
    super(message);
  }
}

function reply(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" },
  });
}

async function sha256(text: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function fail(error: { message: string } | null): void {
  if (error) throw new Error(error.message);
}

const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const token = /^[A-Za-z0-9_-]{43}$/;

function itemID(value: unknown): string {
  if (typeof value !== "string" || !uuid.test(value)) throw new Refusal(400, "bad id");
  return value;
}

function partPaths(mailbox: string, item: string, parts: number): string[] {
  return Array.from({ length: parts }, (_, n) => `${mailbox}/${item}/${n}`);
}

/** Makes the mailbox, finds it, or moves it to a new token. */
async function open(hash: string, replaces: unknown): Promise<string> {
  const found = await db.from("mailboxes").select("id").eq("token_hash", hash).maybeSingle();
  fail(found.error);
  if (found.data) return found.data.id;

  if (typeof replaces === "string" && token.test(replaces)) {
    const moved = await db.from("mailboxes").update({ token_hash: hash })
      .eq("token_hash", await sha256(replaces)).select("id").maybeSingle();
    fail(moved.error);
    if (moved.data) return moved.data.id;
  }

  const any = await db.from("mailboxes").select("id", { count: "exact", head: true });
  fail(any.error);
  if ((any.count ?? 0) > 0) {
    throw new Refusal(403, "This project already has a mailbox, opened with another code.");
  }
  const made = await db.from("mailboxes").insert({ token_hash: hash }).select("id").single();
  fail(made.error);
  return made.data.id;
}

async function mailboxFor(hash: string): Promise<string> {
  const found = await db.from("mailboxes").select("id").eq("token_hash", hash).maybeSingle();
  fail(found.error);
  if (!found.data) throw new Refusal(401, "No mailbox for this code.");
  return found.data.id;
}

async function item(mailbox: string, id: string) {
  const found = await db.from("mailbox_items").select("id, bytes, parts, state")
    .eq("mailbox_id", mailbox).eq("id", id).maybeSingle();
  fail(found.error);
  return found.data;
}

async function remove(mailbox: string, id: string, parts: number): Promise<void> {
  const gone = await db.storage.from(bucket).remove(partPaths(mailbox, id, parts));
  fail(gone.error);
  fail((await db.from("mailbox_items").delete().eq("mailbox_id", mailbox).eq("id", id)).error);
}

// deno-lint-ignore no-explicit-any
async function handle(mailbox: string, body: any): Promise<unknown> {
  switch (body.do) {
    // The phone is about to upload an item: where to?
    case "put": {
      const id = itemID(body.id);
      const bytes = Number(body.bytes), parts = Number(body.parts);
      if (!Number.isSafeInteger(bytes) || bytes <= 0 || !Number.isInteger(parts) || parts < 1 || parts > 512) {
        throw new Refusal(400, "bad size");
      }
      const existing = await item(mailbox, id);
      if (existing && existing.state !== "sending") return { have: true };
      if (existing && (Number(existing.bytes) !== bytes || existing.parts !== parts)) {
        // The phone encrypted it again, to a different length: start over.
        await db.storage.from(bucket).remove(partPaths(mailbox, id, existing.parts));
        fail((await db.from("mailbox_items").update({ bytes, parts }).eq("mailbox_id", mailbox).eq("id", id)).error);
      }
      if (!existing) {
        fail((await db.from("mailbox_items").insert({ id, mailbox_id: mailbox, bytes, parts })).error);
      }
      const urls: string[] = [];
      for (const path of partPaths(mailbox, id, parts)) {
        const signed = await db.storage.from(bucket).createSignedUploadUrl(path, { upsert: true });
        fail(signed.error);
        urls.push(signed.data!.signedUrl);
      }
      return { have: false, urls };
    }

    // The phone says every part is up. Believed only if the sizes add up.
    case "sent": {
      const id = itemID(body.id);
      const found = await item(mailbox, id);
      if (!found) throw new Refusal(404, "no such item");
      if (found.state !== "sending") return { ready: true };
      const listed = await db.storage.from(bucket).list(`${mailbox}/${id}`, { limit: 1000 });
      fail(listed.error);
      const names = new Set((listed.data ?? []).map((o) => o.name));
      const total = (listed.data ?? []).reduce((sum, o) => sum + Number(o.metadata?.size ?? 0), 0);
      const whole = Array.from({ length: found.parts }, (_, n) => String(n)).every((n) => names.has(n));
      if (!whole || total !== Number(found.bytes)) {
        throw new Refusal(409, `Not all of it arrived: ${total} of ${found.bytes} bytes.`);
      }
      fail((await db.from("mailbox_items").update({ state: "ready", ready_at: new Date().toISOString() })
        .eq("mailbox_id", mailbox).eq("id", id)).error);
      return { ready: true };
    }

    // The Mac asks what is waiting, oldest first.
    case "list": {
      const states = body.kept ? ["ready", "taken"] : ["ready"];
      const found = await db.from("mailbox_items").select("id, bytes, parts, state, ready_at")
        .eq("mailbox_id", mailbox).in("state", states).order("created_at").limit(200);
      fail(found.error);
      return { items: found.data };
    }

    // The Mac asks where to download an item from.
    case "get": {
      const id = itemID(body.id);
      const found = await item(mailbox, id);
      if (!found || found.state === "sending") throw new Refusal(404, "no such item");
      const signed = await db.storage.from(bucket)
        .createSignedUrls(partPaths(mailbox, id, found.parts), 3600);
      fail(signed.error);
      return { bytes: found.bytes, urls: signed.data!.map((s) => s.signedUrl) };
    }

    // The Mac has an item safely on disk. Delete it here, or keep it and
    // stop offering it.
    case "took": {
      const id = itemID(body.id);
      const found = await item(mailbox, id);
      if (!found) return { gone: true };
      if (body.keep) {
        fail((await db.from("mailbox_items").update({ state: "taken", taken_at: new Date().toISOString() })
          .eq("mailbox_id", mailbox).eq("id", id)).error);
        return { gone: false };
      }
      await remove(mailbox, id, found.parts);
      return { gone: true };
    }

    // Delete what the Mac already took and left here.
    case "clear": {
      const found = await db.from("mailbox_items").select("id, parts")
        .eq("mailbox_id", mailbox).eq("state", "taken").limit(200);
      fail(found.error);
      for (const row of found.data ?? []) await remove(mailbox, row.id, row.parts);
      return { cleared: found.data?.length ?? 0 };
    }

    // How much is here.
    case "count": {
      const found = await db.from("mailbox_items").select("state, bytes").eq("mailbox_id", mailbox);
      fail(found.error);
      const sum = (state: string) => {
        const rows = (found.data ?? []).filter((r) => r.state === state);
        return { items: rows.length, bytes: rows.reduce((n, r) => n + Number(r.bytes), 0) };
      };
      return { waiting: sum("ready"), kept: sum("taken"), sending: sum("sending") };
    }

    // Delete the mailbox and everything in it.
    case "close": {
      const found = await db.from("mailbox_items").select("id, parts").eq("mailbox_id", mailbox);
      fail(found.error);
      for (const row of found.data ?? []) {
        fail((await db.storage.from(bucket).remove(partPaths(mailbox, row.id, row.parts))).error);
      }
      fail((await db.from("mailboxes").delete().eq("id", mailbox)).error);
      return { closed: true };
    }

    // Everything a device asks on each visit, in one request: what is
    // waiting, how much is here, and the notes changed since last time.
    case "sync": {
      const [list, count, notes] = await Promise.all([
        handle(mailbox, { do: "list" }),
        handle(mailbox, { do: "count" }),
        handle(mailbox, { do: "notes", after: body.after }),
      ]);
      return { ...(list as object), count, ...(notes as object) };
    }

    // Leave a note for the other device.
    case "note": {
      if (typeof body.name !== "string" || typeof body.body !== "string") throw new Refusal(400, "bad note");
      fail((await db.from("mailbox_docs").upsert({
        mailbox_id: mailbox,
        name: body.name,
        body: body.body,
        updated_at: new Date().toISOString(),
      })).error);
      return { saved: true };
    }

    // Read the notes, optionally only those changed after a time.
    case "notes": {
      let query = db.from("mailbox_docs").select("name, body, updated_at").eq("mailbox_id", mailbox);
      if (typeof body.after === "string") query = query.gt("updated_at", body.after);
      const found = await query;
      fail(found.error);
      return { notes: found.data, now: new Date().toISOString() };
    }

    default:
      throw new Refusal(400, "unknown request");
  }
}

Deno.serve(async (request: Request) => {
  try {
    if (request.method !== "POST") throw new Refusal(405, "POST only");
    const presented = request.headers.get("x-mailbox-token") ?? "";
    if (!token.test(presented)) throw new Refusal(401, "No mailbox for this code.");
    const hash = await sha256(presented);
    const body = await request.json().catch(() => {
      throw new Refusal(400, "not JSON");
    });
    if (body.do === "open") return reply(200, { mailbox: await open(hash, body.replaces) });
    return reply(200, await handle(await mailboxFor(hash), body));
  } catch (error) {
    if (error instanceof Refusal) return reply(error.status, { error: error.message });
    console.error(error);
    return reply(500, { error: "The mailbox had a problem." });
  }
});
