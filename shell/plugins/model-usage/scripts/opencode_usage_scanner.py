#!/usr/bin/env python3
"""Read OpenCode's local SQLite session store and emit compact usage stats.

OpenCode keeps per-session token totals in `~/.local/share/opencode/opencode.db`
(or `$XDG_DATA_HOME/opencode/opencode.db`). Scanning that table is fast and
matches the aggregates OpenCode itself tracks. Rate limits are not exposed by
the local store — this provider reports local stats only.

Output shape matches the fields Codex.qml / Claude.qml expect so Main.qml can
treat every adapter the same way.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import sqlite3
import sys
from pathlib import Path
from typing import Any


def expand_path(value: str) -> Path:
  return Path(os.path.expandvars(os.path.expanduser(value))).resolve()


def date_string(value: dt.date) -> str:
  return value.strftime("%Y-%m-%d")


def local_today() -> dt.date:
  return dt.datetime.now().date()


def recent_date_strings(today: dt.date | None = None) -> list[str]:
  day = today or local_today()
  return [date_string(day - dt.timedelta(days=offset)) for offset in range(6, -1, -1)]


def local_day_from_ms(value: Any, fallback: str) -> str:
  try:
    ms = float(value)
  except (TypeError, ValueError):
    return fallback
  if ms <= 0:
    return fallback
  # OpenCode stores millisecond epoch timestamps.
  seconds = ms / 1000.0 if ms > 10_000_000_000 else ms
  try:
    return date_string(dt.datetime.fromtimestamp(seconds).date())
  except (OverflowError, OSError, ValueError):
    return fallback


def number(value: Any) -> int:
  try:
    return max(0, int(round(float(value or 0))))
  except (TypeError, ValueError):
    return 0


def empty_bucket() -> dict[str, int]:
  return {
    "inputTokens": 0,
    "outputTokens": 0,
    "cacheReadInputTokens": 0,
    "cacheCreationInputTokens": 0,
  }


def default_db_candidates() -> list[Path]:
  candidates: list[Path] = []
  env_db = os.environ.get("OPENCODE_DB") or os.environ.get("OPENCODE_DATABASE")
  if env_db:
    candidates.append(expand_path(env_db))

  xdg = os.environ.get("XDG_DATA_HOME")
  if xdg:
    candidates.append(expand_path(xdg) / "opencode" / "opencode.db")

  candidates.append(Path.home() / ".local" / "share" / "opencode" / "opencode.db")
  return candidates


def resolve_db_path(explicit: str | None) -> Path | None:
  paths: list[Path] = []
  if explicit:
    paths.append(expand_path(explicit))
  paths.extend(default_db_candidates())

  seen: set[str] = set()
  for path in paths:
    key = str(path)
    if key in seen:
      continue
    seen.add(key)
    if path.is_file():
      return path
  return paths[0] if paths else None


def model_name(raw: Any) -> str:
  if raw is None:
    return "opencode"
  if isinstance(raw, dict):
    model_id = str(raw.get("id") or "").strip()
    if model_id:
      return model_id
    provider = str(raw.get("providerID") or raw.get("providerId") or "").strip()
    return provider or "opencode"

  text = str(raw).strip()
  if not text:
    return "opencode"
  if text[0] == "{":
    try:
      return model_name(json.loads(text))
    except Exception:
      return text
  return text


def open_readonly(db_path: Path) -> sqlite3.Connection:
  # Prefer URI readonly so a live OpenCode process holding the WAL does not
  # block the bar scanner. Fall back to a plain open if the URI form fails.
  uri = db_path.as_uri() + "?mode=ro"
  try:
    conn = sqlite3.connect(uri, uri=True, timeout=2.0)
  except sqlite3.Error:
    conn = sqlite3.connect(str(db_path), timeout=2.0)
  conn.row_factory = sqlite3.Row
  return conn


def table_columns(conn: sqlite3.Connection, table: str) -> set[str]:
  try:
    rows = conn.execute(f"PRAGMA table_info({table})").fetchall()
  except sqlite3.Error:
    return set()
  return {str(row["name"] if isinstance(row, sqlite3.Row) else row[1]) for row in rows}


def empty_result(
  *,
  ready: bool = True,
  has_local_stats: bool = False,
  status: str = "",
  help_text: str = "",
  db_path: str = "",
) -> dict[str, Any]:
  today = date_string(local_today())
  recent_dates = recent_date_strings()
  return {
    "ready": ready,
    "hasLocalStats": has_local_stats,
    "todayPrompts": 0,
    "todaySessions": 0,
    "todayTotalTokens": 0,
    "todayTokensByModel": {},
    "recentDays": [{"date": day, "messageCount": 0} for day in recent_dates],
    "totalPrompts": 0,
    "totalSessions": 0,
    "activeDays": 0,
    "activeDates": [],
    "modelUsage": {},
    "rateLimitPercent": -1,
    "rateLimitLabel": "",
    "rateLimitResetAt": "",
    "secondaryRateLimitPercent": -1,
    "secondaryRateLimitLabel": "",
    "secondaryRateLimitResetAt": "",
    "tierLabel": "",
    "usageStatusText": status,
    "authHelpText": help_text,
    "dbPath": db_path,
    "today": today,
  }


def scan(db_path: Path) -> dict[str, Any]:
  today = local_today()
  today_s = date_string(today)
  recent_dates = recent_date_strings(today)
  recent_set = set(recent_dates)
  recent = {day: {"date": day, "messageCount": 0} for day in recent_dates}

  today_tokens_by_model: dict[str, int] = {}
  model_usage: dict[str, dict[str, int]] = {}
  sessions_by_day: dict[str, set[str]] = {day: set() for day in recent_dates}
  today_sessions: set[str] = set()
  active_days: set[str] = set()
  total_sessions: set[str] = set()

  today_prompts = 0
  today_total_tokens = 0
  total_prompts = 0

  try:
    conn = open_readonly(db_path)
  except sqlite3.Error as exc:
    return empty_result(
      has_local_stats=False,
      status="OpenCode database unreadable",
      help_text=str(exc),
      db_path=str(db_path),
    )

  try:
    columns = table_columns(conn, "session")
    required = {
      "id",
      "time_updated",
      "tokens_input",
      "tokens_output",
      "tokens_cache_read",
      "tokens_cache_write",
    }
    if not required.issubset(columns):
      return empty_result(
        has_local_stats=False,
        status="OpenCode database schema unsupported",
        help_text="session table is missing token columns",
        db_path=str(db_path),
      )

    has_reasoning = "tokens_reasoning" in columns
    has_model = "model" in columns
    has_created = "time_created" in columns

    select_cols = [
      "id",
      "time_updated",
      "tokens_input",
      "tokens_output",
      "tokens_cache_read",
      "tokens_cache_write",
    ]
    if has_reasoning:
      select_cols.append("tokens_reasoning")
    if has_model:
      select_cols.append("model")
    if has_created:
      select_cols.append("time_created")

    query = f"""
      SELECT {", ".join(select_cols)}
      FROM session
      WHERE COALESCE(tokens_input, 0)
          + COALESCE(tokens_output, 0)
          + COALESCE(tokens_cache_read, 0)
          + COALESCE(tokens_cache_write, 0)
          + COALESCE(tokens_reasoning, 0) > 0
    """

    try:
      rows = conn.execute(query).fetchall()
    except sqlite3.Error as exc:
      return empty_result(
        has_local_stats=False,
        status="OpenCode scan failed",
        help_text=str(exc),
        db_path=str(db_path),
      )
  finally:
    conn.close()

  for row in rows:
    session_id = str(row["id"] or "")
    if not session_id:
      continue

    input_tokens = number(row["tokens_input"])
    output_tokens = number(row["tokens_output"])
    cache_read = number(row["tokens_cache_read"])
    cache_write = number(row["tokens_cache_write"])
    reasoning = number(row["tokens_reasoning"]) if has_reasoning else 0
    # Reasoning is already part of the completion work; fold it into output so
    # the shared input/output/cache buckets stay consistent with Codex/Claude.
    output_tokens += reasoning

    total = input_tokens + output_tokens + cache_read + cache_write
    if total <= 0:
      continue

    stamp = row["time_updated"]
    if (stamp is None or number(stamp) <= 0) and has_created:
      stamp = row["time_created"]
    day = local_day_from_ms(stamp, today_s)
    model = model_name(row["model"] if has_model else None)

    total_sessions.add(session_id)
    # Session rows are aggregates, not per-turn events. Treat each session with
    # recorded usage as one prompt unit so the panel's prompt counters stay
    # meaningful without walking the multi-GB message store.
    total_prompts += 1
    active_days.add(day)

    bucket = model_usage.setdefault(model, empty_bucket())
    bucket["inputTokens"] += input_tokens
    bucket["outputTokens"] += output_tokens
    bucket["cacheReadInputTokens"] += cache_read
    bucket["cacheCreationInputTokens"] += cache_write

    if day in recent_set:
      recent[day]["messageCount"] += total
      sessions_by_day[day].add(session_id)

    if day == today_s:
      today_prompts += 1
      today_sessions.add(session_id)
      today_total_tokens += total
      today_tokens_by_model[model] = today_tokens_by_model.get(model, 0) + total

  return {
    "ready": True,
    "hasLocalStats": True,
    "todayPrompts": today_prompts,
    "todaySessions": len(today_sessions),
    "todayTotalTokens": today_total_tokens,
    "todayTokensByModel": today_tokens_by_model,
    "recentDays": [recent[day] for day in recent_dates],
    "totalPrompts": total_prompts,
    "totalSessions": len(total_sessions),
    "activeDays": len(active_days),
    "activeDates": sorted(active_days),
    "modelUsage": model_usage,
    "rateLimitPercent": -1,
    "rateLimitLabel": "",
    "rateLimitResetAt": "",
    "secondaryRateLimitPercent": -1,
    "secondaryRateLimitLabel": "",
    "secondaryRateLimitResetAt": "",
    "tierLabel": "Local stats",
    "usageStatusText": "",
    "authHelpText": "",
    "dbPath": str(db_path),
    "today": today_s,
  }


def main(argv: list[str] | None = None) -> int:
  parser = argparse.ArgumentParser(description="Scan OpenCode local usage")
  parser.add_argument(
    "db_path",
    nargs="?",
    default=None,
    help="Path to opencode.db (default: XDG/OpenCode data dir)",
  )
  args = parser.parse_args(argv)

  db_path = resolve_db_path(args.db_path)
  if db_path is None or not db_path.is_file():
    result = empty_result(
      has_local_stats=False,
      status="OpenCode data not found",
      help_text="No opencode.db under ~/.local/share/opencode (run opencode once).",
      db_path=str(db_path) if db_path else "",
    )
    print(json.dumps(result, separators=(",", ":")))
    return 0

  result = scan(db_path)
  print(json.dumps(result, separators=(",", ":")))
  return 0


if __name__ == "__main__":
  sys.exit(main())
