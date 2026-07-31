#!/bin/bash

source "$(dirname "$0")/base-test.sh"

require_command jq
require_command python3

TEST_HOME=$(mktemp -d)
trap 'rm -rf "$TEST_HOME"' EXIT

DB="$TEST_HOME/.local/share/opencode/opencode.db"
mkdir -p "$(dirname "$DB")"

python3 - "$DB" <<'PY'
import sqlite3
import sys
import time
from pathlib import Path

db = Path(sys.argv[1])
conn = sqlite3.connect(db)
conn.executescript(
    """
    CREATE TABLE session (
      id TEXT PRIMARY KEY,
      project_id TEXT NOT NULL,
      slug TEXT NOT NULL,
      directory TEXT NOT NULL,
      title TEXT NOT NULL,
      version TEXT NOT NULL,
      time_created INTEGER NOT NULL,
      time_updated INTEGER NOT NULL,
      model TEXT,
      tokens_input INTEGER DEFAULT 0 NOT NULL,
      tokens_output INTEGER DEFAULT 0 NOT NULL,
      tokens_reasoning INTEGER DEFAULT 0 NOT NULL,
      tokens_cache_read INTEGER DEFAULT 0 NOT NULL,
      tokens_cache_write INTEGER DEFAULT 0 NOT NULL
    );
    """
)

now_ms = int(time.time() * 1000)
today_ms = now_ms
# A session from six days ago should still land in the week chart.
week_ms = now_ms - 6 * 24 * 60 * 60 * 1000

rows = [
    (
        "ses_today",
        "proj",
        "today",
        "/tmp",
        "Today",
        "1",
        today_ms,
        today_ms,
        '{"id":"grok-4.5","providerID":"opencode-go"}',
        100,
        20,
        5,
        40,
        10,
    ),
    (
        "ses_week",
        "proj",
        "week",
        "/tmp",
        "Week",
        "1",
        week_ms,
        week_ms,
        '{"id":"deepseek-v4-flash","providerID":"opencode-go"}',
        50,
        10,
        0,
        0,
        0,
    ),
    (
        "ses_empty",
        "proj",
        "empty",
        "/tmp",
        "Empty",
        "1",
        today_ms,
        today_ms,
        None,
        0,
        0,
        0,
        0,
        0,
    ),
]

conn.executemany(
    """
    INSERT INTO session (
      id, project_id, slug, directory, title, version,
      time_created, time_updated, model,
      tokens_input, tokens_output, tokens_reasoning,
      tokens_cache_read, tokens_cache_write
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    """,
    rows,
)
conn.commit()
conn.close()
PY

result=$(
  HOME="$TEST_HOME" \
  XDG_DATA_HOME="$TEST_HOME/.local/share" \
  env -u OPENCODE_DB -u OPENCODE_DATABASE \
  python3 "$ROOT/shell/plugins/model-usage/scripts/opencode_usage_scanner.py"
)

# 100 in + (20 out + 5 reasoning) + 40 cache read + 10 cache write = 175
[[ $(jq -r '.todayTotalTokens' <<<"$result") == "175" ]] ||
  fail "OpenCode scanner sums today's session tokens once" "$result"
pass "OpenCode scanner sums today's session tokens once"

[[ $(jq -r '.todaySessions' <<<"$result") == "1" ]] ||
  fail "OpenCode scanner ignores zero-token sessions" "$result"
pass "OpenCode scanner ignores zero-token sessions"

[[ $(jq -c '.modelUsage["grok-4.5"]' <<<"$result") == '{"inputTokens":100,"outputTokens":25,"cacheReadInputTokens":40,"cacheCreationInputTokens":10}' ]] ||
  fail "OpenCode scanner folds reasoning into output and keeps cache split" "$result"
pass "OpenCode scanner folds reasoning into output and keeps cache split"

[[ $(jq -r '.totalSessions' <<<"$result") == "2" ]] ||
  fail "OpenCode scanner counts all sessions with usage" "$result"
pass "OpenCode scanner counts all sessions with usage"

week_tokens=$(jq -r '[.recentDays[].messageCount] | add' <<<"$result")
[[ $week_tokens == "235" ]] ||
  fail "OpenCode scanner includes the last week of sessions" "$result"
pass "OpenCode scanner includes the last week of sessions"

missing=$(
  HOME="$TEST_HOME/missing" \
  XDG_DATA_HOME="$TEST_HOME/missing/.local/share" \
  env -u OPENCODE_DB -u OPENCODE_DATABASE \
  python3 "$ROOT/shell/plugins/model-usage/scripts/opencode_usage_scanner.py"
)
[[ $(jq -r '.hasLocalStats' <<<"$missing") == "false" ]] ||
  fail "OpenCode scanner reports missing database" "$missing"
pass "OpenCode scanner reports missing database"

[[ $(jq -r '.usageStatusText' <<<"$missing") == "OpenCode data not found" ]] ||
  fail "OpenCode scanner explains a missing database" "$missing"
pass "OpenCode scanner explains a missing database"
