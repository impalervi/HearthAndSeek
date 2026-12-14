"""
pipeline_http.py - Shared HTTP plumbing for every pipeline fetcher: the
identified User-Agent, bounded retries for transient failures, and the
per-stage fetch-health report that run_pipeline.py aggregates.

Deliberately depends only on `requests` (no bs4/lxml), so wowhead_http and
scrape_wowdb can both import it without dragging HTML parsers into every
fetcher.

Lessons (2026-12-12, a ~5-hour DNS outage mid-scrape):
  * A network error (DNS / connection / timeout) or HTTP 5xx is usually a
    blip. get_with_retries() retries those a bounded number of times
    (TRANSIENT_RETRY_DELAYS) before the caller gives up and treats the URL as
    BLOCKED / failed (never cached). Bot checks / 403 / 429 are NOT handled
    here -- callers keep their own, longer back-off for those.
  * Every stage ends with one "HEALTH {json}" line (emit_health) so a run
    that silently degraded -- blocked fetches, stale cache fallbacks -- is
    visible in run_pipeline's final PIPELINE HEALTH section.
"""

from __future__ import annotations

import atexit
import json
import logging
import os
import subprocess
import sys
import threading
import time
from typing import Any, Iterable, Optional

import requests

logger = logging.getLogger("pipeline_http")

# The honest, identified pipeline UA. Wowhead (AWS WAF) and WoWDB
# (Cloudflare) both serve it normally and challenge browser-style UAs.
# Re-exported as scrape_wowdb.HEADERS and wowhead_http.HEADERS.
HEADERS: dict[str, str] = {
    "User-Agent": (
        "HearthAndSeek-DataPipeline/1.0 "
        "(WoW Housing Addon; +https://github.com/ImpalerV/HearthAndSeek)"
    ),
    "Accept": "text/html,application/xhtml+xml",
    "Accept-Language": "en-US,en;q=0.9",
}

# Back-off before each RETRY of a network error / 5xx: 1 try + 3 retries,
# at most 5 + 15 + 45 = 65 s of sleeping per URL (plus the request timeouts).
TRANSIENT_RETRY_DELAYS: tuple[float, ...] = (5, 15, 45)


def is_transient_status(status: int) -> bool:
    """HTTP statuses worth a quick retry (server-side hiccup)."""
    return 500 <= status <= 599


def get_with_retries(
    url: str,
    *,
    headers: Optional[dict] = None,
    timeout: float = 30,
    delays: Optional[Iterable[float]] = None,
    log: Optional[logging.Logger] = None,
) -> tuple[Optional[requests.Response], Optional[str], int]:
    """GET `url`, retrying network errors and 5xx with back-off.

    Returns (response, error, retries_used):
      * (resp, None, n)  -- any response that is not 5xx, OR the last 5xx
                            once the retries are exhausted (caller checks
                            resp.status_code)
      * (None, reason, n) -- a network error persisted through every retry
    """
    log = log or logger
    delays = list(TRANSIENT_RETRY_DELAYS if delays is None else delays)
    used = 0
    while True:
        try:
            resp = requests.get(url, headers=headers or HEADERS, timeout=timeout)
        except requests.RequestException as exc:
            reason = f"request error: {type(exc).__name__}: {exc}"
            resp = None
        else:
            if not is_transient_status(resp.status_code):
                if used:
                    log.info("Recovered %s after %d transient retr%s",
                             url, used, "y" if used == 1 else "ies")
                return resp, None, used
            reason = f"HTTP {resp.status_code}"

        if used >= len(delays):
            if used:
                log.warning("Giving up on %s after %d retries (%s)", url, used, reason)
            if resp is not None:
                return resp, None, used
            return None, reason, used
        log.warning("Transient %s for %s. Retry %d/%d in %gs...",
                    reason, url, used + 1, len(delays), delays[used])
        time.sleep(delays[used])
        used += 1


# ---------------------------------------------------------------------------
# Fetch health
# ---------------------------------------------------------------------------

HEALTH_MARKER = "HEALTH "
HEALTH_FIELDS = ("ok", "not_found", "blocked", "retried", "fallback")
_FIELD_LABELS = {
    "ok": "ok",
    "not_found": "not-found",
    "blocked": "blocked",
    "retried": "retried",
    "fallback": "fell-back-to-cache",
}


class FetchHealth:
    """Process-wide tally of network fetch outcomes (cache hits are not
    counted). `blocked` = gave up on a URL (blocked / transient / failed,
    nothing cached); `retried` = URLs that needed at least one retry;
    `fallback` = items kept from a previous cache/output entry because the
    fresh fetch failed (i.e. stale data shipped this run)."""

    def __init__(self) -> None:
        self.reset()

    def reset(self) -> None:
        self.counts: dict[str, int] = {f: 0 for f in HEALTH_FIELDS}
        self.aborted: Optional[str] = None

    def record(self, field: str, n: int = 1) -> None:
        if field not in self.counts:
            raise KeyError(f"unknown health field {field!r}")
        self.counts[field] += n

    def as_dict(self, stage: str) -> dict:
        out: dict[str, Any] = {"stage": stage, **self.counts}
        if self.aborted:
            out["aborted"] = self.aborted
        return out


HEALTH = FetchHealth()
_emitted = False


def reset_health() -> None:
    """Zero the tally and re-arm emit_health (tests / long-lived callers)."""
    global _emitted
    HEALTH.reset()
    _emitted = False


def note_fallback(n: int = 1) -> None:
    """Record that stale (previously cached / previous output) data was kept
    because the fresh fetch failed."""
    HEALTH.record("fallback", n)


def health_summary(record: dict) -> str:
    """'ok=12 not-found=1 blocked=0 retried=2 fell-back-to-cache=0'."""
    parts = [f"{_FIELD_LABELS[f]}={int(record.get(f, 0))}" for f in HEALTH_FIELDS]
    if record.get("aborted"):
        parts.append("ABORTED")
    return " ".join(parts)


def emit_health(stage: str, stream=None) -> dict:
    """Log the one-line human summary and print the machine-readable
    `HEALTH {json}` marker line (parsed by run_pipeline.py). Once per process."""
    global _emitted
    record = HEALTH.as_dict(stage)
    if _emitted:
        return record
    _emitted = True
    logging.getLogger(stage).info("Fetch health [%s]: %s", stage, health_summary(record))
    out = stream or sys.stdout
    try:
        out.write(HEALTH_MARKER + json.dumps(record, sort_keys=True) + "\n")
        out.flush()
    except (OSError, ValueError):
        pass  # stdout already closed at interpreter exit
    return record


def report_health_at_exit(stage: str) -> None:
    """Call at the top of a stage's main(): the HEALTH line is printed when
    the process exits -- normally, via sys.exit, or via WowheadBlockedAbort."""
    atexit.register(emit_health, stage)


def parse_health_line(line: str) -> Optional[dict]:
    """The record from a `HEALTH {json}` line, or None for any other line."""
    idx = line.find(HEALTH_MARKER + "{")
    if idx < 0:
        return None
    try:
        record = json.loads(line[idx + len(HEALTH_MARKER):].strip())
    except ValueError:
        return None
    return record if isinstance(record, dict) else None


def merge_health(records: list[dict]) -> Optional[dict]:
    """Sum several HEALTH records (a stage normally prints exactly one)."""
    if not records:
        return None
    merged: dict[str, Any] = {f: 0 for f in HEALTH_FIELDS}
    for rec in records:
        for f in HEALTH_FIELDS:
            merged[f] += int(rec.get(f, 0) or 0)
        if rec.get("aborted"):
            merged["aborted"] = rec["aborted"]
    return merged


def is_degraded(record: Optional[dict]) -> bool:
    """True when a stage gave up on fetches, shipped stale data, or aborted."""
    if not record:
        return False
    return bool(record.get("blocked") or record.get("fallback") or record.get("aborted"))


def format_health_report(stage_health: list[tuple[str, Optional[dict]]]) -> tuple[list[str], bool]:
    """Lines for run_pipeline's PIPELINE HEALTH section, plus whether any
    stage was degraded (blocked / failed fetches, stale fallbacks, abort)."""
    lines: list[str] = []
    no_report: list[str] = []
    degraded: list[str] = []
    for stage, rec in stage_health:
        if rec is None:
            no_report.append(stage)
            continue
        flag = "  <-- DEGRADED" if is_degraded(rec) else ""
        lines.append(f"  {stage:<28} {health_summary(rec)}{flag}")
        if is_degraded(rec):
            degraded.append(f"{stage} (blocked={rec.get('blocked', 0)}, "
                            f"fell-back-to-cache={rec.get('fallback', 0)}"
                            + (", aborted" if rec.get("aborted") else "") + ")")
    if no_report:
        lines.append(f"  (no network fetches reported: {', '.join(no_report)})")
    if degraded:
        lines.append("")
        lines.append(f"WARNING: {len(degraded)} stage(s) had blocked/failed fetches or "
                     f"fell back to stale cached data: {'; '.join(degraded)}")
        lines.append("WARNING: the generated data may be incomplete or stale for those "
                     "items. Re-run those stages once the network/site is healthy.")
    return lines, bool(degraded)


def run_streaming(cmd: list[str], cwd: str, timeout: float) -> tuple[Optional[int], list[dict]]:
    """Run a stage subprocess, echoing its combined stdout/stderr live while
    collecting HEALTH records. Returns (returncode, records); returncode is
    None on timeout (the process is killed)."""
    env = dict(os.environ)
    # Piped (not a console), a child's stdout would default to the locale
    # codec and crash on non-ASCII names; we pass the bytes through as-is.
    env.setdefault("PYTHONIOENCODING", "utf-8")
    proc = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, env=env)
    records: list[dict] = []
    sink = getattr(sys.stdout, "buffer", None)

    def _scan(line: bytes) -> None:
        rec = parse_health_line(line.decode("utf-8", "replace"))
        if rec is not None:
            records.append(rec)

    def _pump() -> None:
        # Echo whatever arrives immediately (read1, not readline): a stage
        # may prompt with input() and its prompt has no trailing newline.
        assert proc.stdout is not None
        pending = b""
        while True:
            chunk = proc.stdout.read1(65536)
            if not chunk:
                break
            try:
                if sink is not None:
                    sink.write(chunk)
                    sink.flush()
                else:
                    sys.stdout.write(chunk.decode("utf-8", "replace"))
                    sys.stdout.flush()
            except (OSError, ValueError):
                pass
            pending += chunk
            *lines, pending = pending.split(b"\n")
            for line in lines:
                _scan(line)
        if pending:
            _scan(pending)
        proc.stdout.close()

    reader = threading.Thread(target=_pump, daemon=True)
    reader.start()
    try:
        returncode: Optional[int] = proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
        returncode = None
    reader.join(timeout=10)
    return returncode, records
