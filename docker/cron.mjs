// Calls /api/cron/checks every CRON_INTERVAL_SECONDS (default 600): operational alerts,
// queued webhooks and subscription states. Started by docker/entrypoint.sh.
const port = process.env.PORT || "3000";
const url = `http://127.0.0.1:${port}/api/cron/checks`;
const everyMs = Math.max(60, Number(process.env.CRON_INTERVAL_SECONDS) || 600) * 1000;

async function tick() {
  try {
    const res = await fetch(url, {
      headers: { authorization: `Bearer ${process.env.CRON_SECRET}` },
      signal: AbortSignal.timeout(5 * 60_000),
    });
    const body = (await res.text()).slice(0, 300);
    console.log(`[cron] ${res.status} ${body}`);
  } catch (e) {
    console.error(`[cron] failed: ${e instanceof Error ? e.message : e}`);
  }
}

setTimeout(function loop() {
  tick().finally(() => setTimeout(loop, everyMs));
}, everyMs);

process.on("SIGTERM", () => process.exit(0));
