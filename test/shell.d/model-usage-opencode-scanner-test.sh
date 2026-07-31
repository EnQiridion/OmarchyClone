#!/bin/bash

source "$(dirname "$0")/base-test.sh"

require_command jq
require_command python3

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

TEST_HOME="$TEST_ROOT/home"
XDG_HOME="$TEST_ROOT/xdg"
DB="$XDG_HOME/opencode/opencode.db"
CHANNEL_DB="$XDG_HOME/opencode/opencode-dev.db"
STALE_DB="$TEST_HOME/.local/share/opencode/opencode.db"

python3 - "$DB" "$STALE_DB" "$CHANNEL_DB" <<'PY'
import datetime as dt
import json
import os
import sqlite3
import sys
from pathlib import Path


def create_db(path, messages):
  path.parent.mkdir(parents=True, exist_ok=True)
  conn = sqlite3.connect(path)
  conn.execute(
    """
    CREATE TABLE message (
      id TEXT PRIMARY KEY,
      session_id TEXT NOT NULL,
      time_created INTEGER NOT NULL,
      data TEXT NOT NULL
    )
    """
  )
  conn.executemany("INSERT INTO message VALUES (?, ?, ?, ?)", messages)
  conn.commit()
  conn.close()


now = dt.datetime.now()
today_ms = int(now.timestamp() * 1000)
week_ms = int((now - dt.timedelta(days=6)).timestamp() * 1000)

create_db(
  Path(sys.argv[1]),
  [
    (
      "msg_today",
      "shared_session",
      today_ms,
      json.dumps(
        {
          "role": "assistant",
          "providerID": "opencode-go",
          "modelID": "grok-4.5",
          "tokens": {
            "input": 100,
            "output": 20,
            "reasoning": 5,
            "cache": {"read": 40, "write": 10},
          },
        }
      ),
    ),
    (
      "msg_week",
      "shared_session",
      week_ms,
      json.dumps(
        {
          "role": "assistant",
          "providerID": "opencode-go",
          "modelID": "deepseek-v4-flash",
          "tokens": {
            "input": 50,
            "output": 10,
            "reasoning": 0,
            "cache": {"read": 0, "write": 0},
          },
        }
      ),
    ),
    ("msg_user", "shared_session", today_ms, json.dumps({"role": "user"})),
    (
      "msg_empty",
      "empty_session",
      today_ms,
      json.dumps(
        {
          "role": "assistant",
          "modelID": "empty",
          "tokens": {"input": 0, "output": 0, "cache": {"read": 0, "write": 0}},
        }
      ),
    ),
    ("msg_malformed", "bad_session", today_ms, "{"),
  ],
)

create_db(
  Path(sys.argv[2]),
  [
    (
      "msg_stale",
      "stale_session",
      today_ms,
      json.dumps(
        {
          "role": "assistant",
          "modelID": "stale",
          "tokens": {"input": 999, "output": 0, "cache": {"read": 0, "write": 0}},
        }
      ),
    )
  ],
)

create_db(
  Path(sys.argv[3]),
  [
    (
      "msg_channel",
      "channel_session",
      today_ms,
      json.dumps(
        {
          "role": "assistant",
          "modelID": "channel-model",
          "tokens": {"input": 321, "output": 0, "cache": {"read": 0, "write": 0}},
        }
      ),
    )
  ],
)
os.utime(Path(sys.argv[3]), ns=(1, 1))
PY

result=$(
  HOME="$TEST_HOME" \
  XDG_DATA_HOME="$XDG_HOME" \
  env -u OPENCODE_DB -u OPENCODE_DATABASE \
  python3 "$ROOT/shell/plugins/model-usage/scripts/opencode_usage_scanner.py"
)

[[ $(jq -r '.todayTotalTokens' <<<"$result") == "175" ]] ||
  fail "OpenCode scanner sums today's assistant-message tokens" "$result"
pass "OpenCode scanner sums today's assistant-message tokens"

[[ $(jq -r '.todayPrompts' <<<"$result") == "1" ]] ||
  fail "OpenCode scanner counts assistant responses as prompts" "$result"
pass "OpenCode scanner counts assistant responses as prompts"

[[ $(jq -r '.todaySessions' <<<"$result") == "1" ]] ||
  fail "OpenCode scanner ignores non-usage messages and sessions" "$result"
pass "OpenCode scanner ignores non-usage messages and sessions"

[[ $(jq -r '.totalPrompts' <<<"$result") == "2" ]] ||
  fail "OpenCode scanner counts usage messages across days" "$result"
pass "OpenCode scanner counts usage messages across days"

[[ $(jq -r '.totalSessions' <<<"$result") == "1" ]] ||
  fail "OpenCode scanner deduplicates a multi-day session" "$result"
pass "OpenCode scanner deduplicates a multi-day session"

[[ $(jq -c '.modelUsage["grok-4.5"]' <<<"$result") == '{"inputTokens":100,"outputTokens":25,"cacheReadInputTokens":40,"cacheCreationInputTokens":10}' ]] ||
  fail "OpenCode scanner folds reasoning into the correct model" "$result"
pass "OpenCode scanner folds reasoning into the correct model"

[[ $(jq -r '.modelUsage["deepseek-v4-flash"].inputTokens' <<<"$result") == "50" ]] ||
  fail "OpenCode scanner preserves model switches within a session" "$result"
pass "OpenCode scanner preserves model switches within a session"

[[ $(jq -r '[.recentDays[].messageCount] | add' <<<"$result") == "235" ]] ||
  fail "OpenCode scanner attributes tokens to their message dates" "$result"
pass "OpenCode scanner attributes tokens to their message dates"

[[ $(jq -r '.activeDays' <<<"$result") == "2" ]] ||
  fail "OpenCode scanner counts distinct message dates" "$result"
pass "OpenCode scanner counts distinct message dates"

[[ $(jq -r '.dbPath' <<<"$result") == "$DB" ]] ||
  fail "OpenCode scanner prefers XDG data over a stale home database" "$result"
pass "OpenCode scanner prefers XDG data over a stale home database"

python3 - "$CHANNEL_DB" <<'PY'
import os
import sys
import time
from pathlib import Path

wal = Path(sys.argv[1] + "-wal")
wal.touch()
now = time.time_ns()
os.utime(wal, ns=(now, now))
PY

channel_result=$(
  HOME="$TEST_HOME" \
  XDG_DATA_HOME="$XDG_HOME" \
  env -u OPENCODE_DB -u OPENCODE_DATABASE \
  python3 "$ROOT/shell/plugins/model-usage/scripts/opencode_usage_scanner.py"
)

[[ $(jq -r '.dbPath' <<<"$channel_result") == "$CHANNEL_DB" ]] ||
  fail "OpenCode scanner follows the database with recent WAL activity" "$channel_result"
pass "OpenCode scanner follows the database with recent WAL activity"

[[ $(jq -r '.todayTotalTokens' <<<"$channel_result") == "321" ]] ||
  fail "OpenCode scanner reads the active channel database" "$channel_result"
pass "OpenCode scanner reads the active channel database"

MISSING_DB="$TEST_ROOT/explicit/missing.db"
missing=$(
  HOME="$TEST_HOME" \
  XDG_DATA_HOME="$XDG_HOME" \
  env -u OPENCODE_DB -u OPENCODE_DATABASE \
  python3 "$ROOT/shell/plugins/model-usage/scripts/opencode_usage_scanner.py" "$MISSING_DB"
)

[[ $(jq -r '.hasLocalStats' <<<"$missing") == "false" ]] ||
  fail "OpenCode scanner reports a missing explicit database" "$missing"
pass "OpenCode scanner reports a missing explicit database"

[[ $(jq -r '.dbPath' <<<"$missing") == "$MISSING_DB" ]] ||
  fail "OpenCode scanner treats an explicit path as authoritative" "$missing"
pass "OpenCode scanner treats an explicit path as authoritative"
