"""
wowhead_http.py - Shared HTTP identity and response classification for every
Wowhead fetcher in the pipeline.

Lessons (2026-12-12):
  * Wowhead (AWS WAF) answers browser-style User-Agents and curl_cffi Chrome
    impersonation with HTTP 202 + a ~2KB JavaScript bot-check page (or a
    CloudFront 403). The honest, identified pipeline UA via plain `requests`
    gets the real page. WoWDB has the same rule, so both share one UA string
    (pipeline_http.HEADERS, re-exported here and as scrape_wowdb.HEADERS).
  * A 202 / bot-check / 403 / 429 / 5xx / network error is TRANSIENT, never
    "no data". `fetch()` returns the BLOCKED sentinel for all of them and the
    caller must log + skip WITHOUT writing a cache entry. Only a 404/410 (None)
    or a real 200 page that lacks the wanted data may be cached as empty.
  * Network errors (DNS / connection / timeout) and 5xx are first retried
    with a short back-off (pipeline_http.TRANSIENT_RETRY_DELAYS: 5/15/45 s)
    so a brief blip doesn't cost the URL; bot check / 403 / 429 keep their
    own, longer `retry_delays` back-off. Both budgets are bounded per URL.
  * After MAX_CONSECUTIVE_BLOCKS blocked URLs in a row the process aborts with
    WowheadBlockedAbort instead of grinding through the rest of the stage.
  * On BLOCKED, a full-rewrite stage must keep the item's previously cached
    good value (or its previous output entry) instead of dropping it, and
    call note_fallback(); every stage reports its tally via
    pipeline_http.report_health_at_exit() (a "HEALTH {json}" line).
"""

from __future__ import annotations

import json
import logging
import time
from typing import Any, Iterable, Optional

import requests  # noqa: F401  (tests patch wowhead_http.requests.get)

import pipeline_http
from pipeline_http import HEADERS as _IDENTIFIED_HEADERS
from pipeline_http import note_fallback, report_health_at_exit  # noqa: F401  (re-exported)

logger = logging.getLogger("wowhead_http")

# The identified pipeline UA (single source of truth: pipeline_http.HEADERS;
# importing it no longer drags scrape_wowdb's bs4 dependency into fetchers).
HEADERS: dict[str, str] = dict(_IDENTIFIED_HEADERS)

# Returned by fetch() for any transient/blocked outcome. Callers compare with
# `is BLOCKED` / `== BLOCKED` and must NOT cache anything for that URL.
BLOCKED = "__BLOCKED__"

# Statuses worth backing off and retrying (bot check, WAF block, rate limit).
RETRY_STATUSES = (202, 403, 429)
# Network errors and 5xx get a quick bounded retry first (see pipeline_http).
TRANSIENT_RETRY_DELAYS = pipeline_http.TRANSIENT_RETRY_DELAYS
# Statuses that mean "this entity genuinely does not exist" (cacheable).
NOT_FOUND_STATUSES = (404, 410)

# Circuit breaker: abort after this many consecutive blocked URLs.
MAX_CONSECUTIVE_BLOCKS = 5

# The AWS WAF challenge page is ~2KB; real Wowhead pages are 30KB+ (tooltip
# JSON is small but never contains these markers). Note real pages DO contain
# "awsWafCookieDomainList", so that string is not used as a marker.
_BOT_CHECK_MAX_BYTES = 16384
_BOT_CHECK_MARKERS = ("gokuProps", "AwsWafIntegration", 'id="challenge-container"')

_consecutive_blocks = 0
_blocked_total = 0  # monotonic; lets compound lookups detect a nested block


class WowheadBlockedAbort(SystemExit):
    """Raised when Wowhead keeps blocking us. Subclasses SystemExit so the
    per-item `except Exception` handlers in the scrapers cannot swallow it:
    the stage exits non-zero (run_pipeline stops) and nothing is cached."""


def is_bot_check_page(text: Optional[str], headers: Any = None) -> bool:
    """True if a response body is Wowhead's AWS WAF bot-check/challenge page."""
    if headers is not None:
        try:
            if (headers.get("x-amzn-waf-action") or "").lower() == "challenge":
                return True
        except AttributeError:
            pass
    if not text or len(text) > _BOT_CHECK_MAX_BYTES:
        return False
    return any(marker in text for marker in _BOT_CHECK_MARKERS)


def reset_block_counter() -> None:
    global _consecutive_blocks
    _consecutive_blocks = 0


def block_marker() -> int:
    """Snapshot for blocked_since(): take it before a compound lookup (one that
    calls several fetch helpers) and skip that lookup's own cache write if any
    nested fetch was blocked in the meantime."""
    return _blocked_total


def blocked_since(marker: int) -> bool:
    return _blocked_total != marker


def _note_ok() -> None:
    global _consecutive_blocks
    _consecutive_blocks = 0


def _note_blocked(url: str, reason: str) -> None:
    global _consecutive_blocks, _blocked_total
    _consecutive_blocks += 1
    _blocked_total += 1
    logger.warning("Wowhead blocked/transient (%s) for %s -- not cached [%d/%d in a row]",
                   reason, url, _consecutive_blocks, MAX_CONSECUTIVE_BLOCKS)
    pipeline_http.HEALTH.record("blocked")
    if _consecutive_blocks >= MAX_CONSECUTIVE_BLOCKS:
        pipeline_http.HEALTH.aborted = (
            f"{_consecutive_blocks} consecutive blocked Wowhead fetches")
        raise WowheadBlockedAbort(
            f"ABORT: Wowhead returned {_consecutive_blocks} consecutive "
            f"blocked/transient responses (last: {reason} for {url}). Nothing "
            f"was cached for them. Check that requests use the identified "
            f"pipeline User-Agent (wowhead_http.HEADERS, plain requests, no "
            f"curl_cffi), then wait and re-run."
        )


def fetch(
    url: str,
    *,
    expect_json: bool = False,
    timeout: float = 30,
    retry_delays: Iterable[float] = (30,),
    transient_delays: Optional[Iterable[float]] = None,
) -> Any:
    """GET a Wowhead URL with the identified UA via plain `requests`.

    Returns:
      * parsed JSON (expect_json) or response text  -- genuine 200
      * None                                       -- 404/410 (cacheable "not found")
      * BLOCKED                                    -- 202 / bot check / 403 / 429 /
                                                      5xx / other status / network
                                                      error / invalid JSON (never cache)

    Network errors and 5xx are retried after `transient_delays` (default
    TRANSIENT_RETRY_DELAYS = 5/15/45 s); 202 / bot check / 403 / 429 after
    `retry_delays`. Each budget is spent at most once per call, so the
    worst-case sleep is sum(retry_delays) + sum(transient_delays).
    Callers do their own inter-request throttling.
    """
    delays = list(retry_delays)
    transient = list(TRANSIENT_RETRY_DELAYS if transient_delays is None else transient_delays)
    attempt = 0
    transient_used = 0

    def _blocked(reason: str) -> str:
        if attempt or transient_used:
            pipeline_http.HEALTH.record("retried")
        _note_blocked(url, reason)
        return BLOCKED

    def _done(outcome: str, value: Any) -> Any:
        if attempt or transient_used:
            pipeline_http.HEALTH.record("retried")
        pipeline_http.HEALTH.record(outcome)
        _note_ok()
        return value

    while True:
        resp, error, used = pipeline_http.get_with_retries(
            url, headers=HEADERS, timeout=timeout,
            delays=transient[transient_used:], log=logger)
        transient_used += used
        if resp is None:
            return _blocked(error or "request error")

        status = resp.status_code
        if pipeline_http.is_transient_status(status):
            return _blocked(f"HTTP {status}"
                            + (f" after {transient_used} retries" if transient_used else ""))

        bot_check = status == 202 or (status == 200 and is_bot_check_page(resp.text, resp.headers))
        if bot_check or status in RETRY_STATUSES:
            reason = f"HTTP {status}" + (" bot check" if bot_check else "")
            if attempt < len(delays):
                logger.warning("%s for %s. Retry %d/%d in %ds...",
                               reason, url, attempt + 1, len(delays), delays[attempt])
                time.sleep(delays[attempt])
                attempt += 1
                continue
            return _blocked(reason)

        if status in NOT_FOUND_STATUSES:
            logger.debug("HTTP %d (not found) for %s", status, url)
            return _done("not_found", None)

        if status != 200:
            return _blocked(f"HTTP {status}")

        if expect_json:
            try:
                data = resp.json()
            except (ValueError, json.JSONDecodeError):
                return _blocked("invalid JSON")
            return _done("ok", data)

        return _done("ok", resp.text)
