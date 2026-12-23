/// Radio dongle status and restarts.
///
/// The reader machine sits behind a home router, so the panel cannot call it.
/// Instead the reader reports in every minute, and a restart asked for here
/// waits in the database until the next report collects it.

import type { Env } from "./env";
import { isUtilityId } from "./utilities";

/** Three missed reports in a row and the reader counts as offline. */
const ONLINE_SECONDS = 3 * 60;
/** A restart nobody collected in this time is dropped rather than sprung on a machine that just came back. */
const PENDING_SECONDS = 10 * 60;
/** The reader may wait for a reading to finish and then try several steps. */
const RUNNING_SECONDS = 15 * 60;
/** Pause between two restarts asked for by hand. */
const MANUAL_GAP_SECONDS = 2 * 60;
const KEEP_DAYS = 90;

interface MeterStatus {
  failures: number;
  last: string | null;
  /** Open alert on the reader: "usb", "signal" or "reader". */
  problem: string | null;
}

interface ResetRow {
  id: number;
  source: "manual" | "auto";
  status: "pending" | "running" | "ok" | "failed" | "expired";
  requested_at: string;
  started_at: string | null;
  finished_at: string | null;
  method: string | null;
  detail: string | null;
}

export interface Outcome {
  status: number;
  body: unknown;
}

const ago = (seconds: number) => new Date(Date.now() - seconds * 1000).toISOString();

const record = (value: unknown): Record<string, unknown> =>
  value !== null && typeof value === "object" && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : {};

/** Short text or null; whatever else arrives is not worth storing. */
const short = (value: unknown, max = 120): string | null =>
  typeof value === "string" && value !== "" ? value.slice(0, max) : null;

const isoOrNull = (value: unknown): string | null => {
  const ms = typeof value === "string" ? Date.parse(value) : NaN;
  return Number.isNaN(ms) ? null : new Date(ms).toISOString();
};

function metersFrom(value: unknown): Record<string, MeterStatus> {
  const out: Record<string, MeterStatus> = {};
  for (const [name, raw] of Object.entries(record(value))) {
    if (!isUtilityId(name)) continue;
    const m = record(raw);
    out[name] = {
      failures: Number.isInteger(m.failures) && (m.failures as number) > 0 ? (m.failures as number) : 0,
      last: isoOrNull(m.last),
      problem: short(m.problem, 20),
    };
  }
  return out;
}

/** Gives up on restarts that were never collected or never answered. */
function expireStale(env: Env): D1PreparedStatement {
  return env.DB.prepare(
    `UPDATE dongle_resets SET status = 'expired', finished_at = ?
     WHERE (status = 'pending' AND requested_at < ?) OR (status = 'running' AND started_at < ?)`,
  ).bind(ago(0), ago(PENDING_SECONDS), ago(RUNNING_SECONDS));
}

/** One report from the reader. Answers with a restart when one is waiting. */
export async function heartbeat(env: Env, input: unknown): Promise<Outcome> {
  const body = record(input);
  if (typeof body.usb_present !== "boolean") {
    return { status: 400, body: { error: "usb_present missing" } };
  }

  const now = ago(0);
  const statements = [
    env.DB.prepare(
      `INSERT INTO dongle_status (id, seen_at, usb_present, meters) VALUES (1, ?, ?, ?)
       ON CONFLICT(id) DO UPDATE SET
         seen_at = excluded.seen_at, usb_present = excluded.usb_present, meters = excluded.meters`,
    ).bind(now, body.usb_present ? 1 : 0, JSON.stringify(metersFrom(body.meters))),
  ];

  // The answer to a restart asked for here. One that arrives after we gave up
  // on it is still the truth, so it may replace "expired".
  const ack = record(body.ack);
  if (Number.isInteger(ack.id)) {
    statements.push(
      env.DB.prepare(
        `UPDATE dongle_resets SET status = ?, finished_at = ?, method = ?, detail = ?
         WHERE id = ? AND status IN ('running', 'expired')`,
      ).bind(ack.ok === true ? "ok" : "failed", now, short(ack.method, 40), short(ack.detail), ack.id),
    );
  }

  // The reader repeats its last restart in every report; the time tells them apart.
  const last = record(body.last_reset);
  const at = isoOrNull(last.at);
  if (last.source === "auto" && at && at > ago(KEEP_DAYS * 86_400)) {
    statements.push(
      env.DB.prepare(
        `INSERT INTO dongle_resets (source, status, requested_at, started_at, finished_at, method, detail)
         SELECT 'auto', ?1, ?2, ?2, ?2, ?3, ?4
         WHERE NOT EXISTS (SELECT 1 FROM dongle_resets WHERE source = 'auto' AND finished_at = ?2)`,
      ).bind(last.ok === true ? "ok" : "failed", at, short(last.method, 40), short(last.detail)),
    );
  }

  statements.push(expireStale(env));
  await env.DB.batch(statements);

  const claimed = await env.DB.prepare(
    `UPDATE dongle_resets SET status = 'running', started_at = ?
     WHERE id = (SELECT id FROM dongle_resets WHERE status = 'pending' ORDER BY id LIMIT 1)
     RETURNING id`,
  )
    .bind(now)
    .first<{ id: number }>();

  return { status: 200, body: { command: claimed ? { id: claimed.id, action: "restart" } : null } };
}

async function lastStatus(env: Env) {
  const row = await env.DB.prepare(
    "SELECT seen_at, usb_present, meters FROM dongle_status WHERE id = 1",
  ).first<{ seen_at: string; usb_present: number; meters: string }>();
  return row ? { ...row, online: row.seen_at > ago(ONLINE_SECONDS) } : null;
}

/** Everything the card on the dashboard shows. */
export async function dongleState(env: Env): Promise<unknown> {
  await expireStale(env).run();
  const status = await lastStatus(env);
  const { results } = await env.DB.prepare(
    "SELECT * FROM dongle_resets ORDER BY requested_at DESC, id DESC LIMIT 5",
  ).all<ResetRow>();

  return {
    seen_at: status?.seen_at ?? null,
    online: status?.online ?? false,
    usb_present: status ? status.usb_present === 1 : null,
    meters: status ? (JSON.parse(status.meters) as Record<string, MeterStatus>) : {},
    active: results.find((r) => r.status === "pending" || r.status === "running") ?? null,
    last_reset: results.find((r) => r.status !== "pending" && r.status !== "running") ?? null,
  };
}

/** Queues a restart for the reader's next report. */
export async function requestRestart(env: Env): Promise<Outcome> {
  await expireStale(env).run();
  if (!(await lastStatus(env))?.online) return { status: 409, body: { error: "offline" } };

  // Checked and written in one statement, so two people pressing at once
  // still queue a single restart.
  const queued = await env.DB.prepare(
    `INSERT INTO dongle_resets (source, status, requested_at)
     SELECT 'manual', 'pending', ?1
     WHERE NOT EXISTS (
       SELECT 1 FROM dongle_resets
       WHERE status IN ('pending', 'running') OR (source = 'manual' AND requested_at > ?2))
     RETURNING id`,
  )
    .bind(ago(0), ago(MANUAL_GAP_SECONDS))
    .first<{ id: number }>();

  if (queued) return { status: 202, body: { id: queued.id } };
  const busy = await env.DB.prepare(
    "SELECT 1 FROM dongle_resets WHERE status IN ('pending', 'running') LIMIT 1",
  ).first();
  return busy
    ? { status: 409, body: { error: "already restarting" } }
    : { status: 429, body: { error: "too soon" } };
}

export async function pruneResets(env: Env): Promise<void> {
  await env.DB.prepare("DELETE FROM dongle_resets WHERE requested_at < ?")
    .bind(ago(KEEP_DAYS * 86_400))
    .run();
}
