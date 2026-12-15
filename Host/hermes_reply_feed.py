"""Read completed replies from the paired Hermes profile's local SQLite store."""

from contextlib import closing
import json
import os
import sqlite3

from attention_relay import atomic_json, read_secret, reply_preview

BATCH_SIZE = 16
_EFFECTIVE_CWD = """COALESCE(NULLIF(s.cwd, ''), CASE WHEN json_valid(s.model_config)
                      THEN json_extract(s.model_config, '$.cwd') END)"""
PAIRED_CHAT = f"""CASE
                    WHEN {_EFFECTIVE_CWD} IS NULL THEN NULL
                    ELSE COALESCE(NULLIF(rtrim({_EFFECTIVE_CWD}, '/'), ''), '/')
                  END IN (?, ?)
                AND s.source IN ('local', 'acp')"""
RESULT_PREFIX = "gateway.admission.result.v1."


def _workspace_candidates(workspace):
    normalized = workspace.rstrip("/") or "/"
    resolved = os.path.realpath(workspace).rstrip("/") or "/"
    return normalized, resolved


def _assistant_row_preview(db, session_id, row_id):
    """Read stored assistant text for *row_id* when final_response yielded no preview."""
    if type(row_id) is not int or row_id <= 0:
        return None
    try:
        found = db.execute(
            "SELECT content FROM messages WHERE id = ? AND session_id = ? AND role = 'assistant' LIMIT 1",
            (row_id, session_id),
        ).fetchone()
    except sqlite3.OperationalError:
        return None
    return reply_preview(found[0]) if found else None


def _cron_note_preview(payload_json):
    """Return reply preview text when *payload_json* is a local cron completion-note admission."""
    if not isinstance(payload_json, str) or not payload_json:
        return None
    try:
        payload = json.loads(payload_json)
    except (ValueError, TypeError):
        return None
    if not isinstance(payload, dict):
        return None
    local_auto = payload.get("local_automation_v1")
    identity = local_auto.get("identity") if isinstance(local_auto, dict) else None
    if not isinstance(identity, str):
        return None
    try:
        parsed = json.loads(identity)
    except (ValueError, TypeError):
        return None
    if not (isinstance(parsed, list) and parsed and parsed[0] == "cron"):
        return None
    return reply_preview(payload.get("text"))


def _completion_note_row_id(db, session_id, admission_id):
    """Find the persisted ``messages.id`` for a cron completion note admission, if present."""
    try:
        found = db.execute(
            """
            SELECT id FROM messages
            WHERE session_id = ? AND display_kind = 'internal_notification'
              AND json_valid(display_metadata)
              AND json_extract(display_metadata, '$.completion_admission') = ?
            ORDER BY id DESC LIMIT 1
            """,
            (session_id, admission_id),
        ).fetchone()
    except sqlite3.OperationalError:
        return None
    return found[0] if found and type(found[0]) is int and found[0] > 0 else None


class HermesReplyFeed:
    def __init__(self, home, workspace, state_dir, logical_id):
        self.database = home / "state.db"
        self.workspace = workspace
        self.checkpoint = state_dir / "reply-checkpoint.json"
        self.logical_id = logical_id

    def save(self, checkpoint):
        atomic_json(self.checkpoint, checkpoint)

    def read(self):
        try:
            cursor = json.loads(read_secret(self.checkpoint))
        except FileNotFoundError:
            cursor = None
        try:
            stat = self.database.stat()
        except FileNotFoundError:
            return None, []
        database = [stat.st_dev, stat.st_ino]

        ws_a, ws_b = _workspace_candidates(self.workspace)

        # Admissions are ordered when they enter the queue, not when they finish.
        # Carry unfinished admissions across scans so a slow turn cannot be skipped.
        with closing(sqlite3.connect(self.database.as_uri() + "?mode=ro", uri=True, timeout=2)) as db:
            db.execute("BEGIN")
            if cursor is None or cursor.get("database") != database:
                seq = db.execute("SELECT COALESCE(MAX(seq), 0) FROM session_admissions").fetchone()[0]
                waiting = db.execute(f"""
                    SELECT a.seq FROM session_admissions a JOIN sessions s ON s.id = a.target_session_id
                    WHERE {PAIRED_CHAT} AND a.status != 'terminal'
                    ORDER BY a.seq
                """, (ws_a, ws_b)).fetchall()
                return {"database": database, "seq": seq, "waiting": [row[0] for row in waiting]}, []

            previous = cursor["seq"]
            prev_waiting = set(cursor.get("waiting") or [])
            seq = db.execute("""
                SELECT MAX(seq) FROM
                    (SELECT seq FROM session_admissions WHERE seq > ? ORDER BY seq LIMIT ?)
            """, (previous, BATCH_SIZE)).fetchone()[0]
            seq = previous if seq is None else seq
            rows = db.execute(f"""
                WITH selected AS (
                    SELECT seq FROM session_admissions WHERE seq > ? AND seq <= ?
                    UNION SELECT value FROM json_each(?)
                )
                SELECT a.seq, a.admission_id, a.target_session_id, a.status, a.outcome,
                       CASE WHEN a.outcome = 'completed' THEN r.value END,
                       CASE WHEN a.outcome = 'completed' THEN
                         COALESCE(json_extract(a.payload_json, '$.local_automation_v1.notification_category'),
                                  json_extract(a.payload_json, '$.native_text_v1.automation.notification_category'))
                       END,
                       CASE WHEN a.outcome = 'completed' THEN a.payload_json END
                FROM selected
                JOIN session_admissions a ON a.seq = selected.seq
                JOIN sessions s ON s.id = a.target_session_id
                LEFT JOIN state_meta r ON a.outcome = 'completed' AND r.key = ? || a.admission_id
                WHERE {PAIRED_CHAT}
                ORDER BY a.seq
            """, (previous, seq, json.dumps(cursor["waiting"]), RESULT_PREFIX, ws_a, ws_b)).fetchall()

            waiting, replies = [], []
            for number, event_id, session, status, outcome, saved, category, payload_json in rows:
                if status != "terminal":
                    waiting.append(number)
                elif category != "diagnostic":
                    if outcome == "completed" and saved is None:
                        text = _cron_note_preview(payload_json)
                        if text:
                            row = _completion_note_row_id(db, session, event_id)
                        elif number not in prev_waiting:
                            # Defer once in case state_meta settles just after session_admissions.
                            waiting.append(number)
                            continue
                        else:
                            continue
                    else:
                        result = json.loads(saved).get("result", {}) if saved else {}
                        if result.get("response_reused"):
                            continue
                        raw_final = result.get("final_response") if saved else None
                        text = reply_preview(raw_final) if saved else None
                        row = (result.get("persisted_turn") or {}).get("final_assistant_row_id") if saved else None
                        if not text:
                            cron_text = _cron_note_preview(payload_json)
                            if cron_text:
                                text = cron_text
                                row = _completion_note_row_id(db, session, event_id)
                            else:
                                text = _assistant_row_preview(db, session, row)
                                if not text and isinstance(raw_final, str) and raw_final.strip():
                                    text = "Reply ready"
                                if not text:
                                    continue
                    if len(replies) >= BATCH_SIZE:
                        # A group of previously running turns can all settle between scans.
                        waiting.append(number)
                        continue
                    replies.append((self.logical_id(session), event_id, text, row))
        checkpoint = {"database": database, "seq": seq, "waiting": waiting}
        return (None if not replies and checkpoint == cursor else checkpoint), replies
