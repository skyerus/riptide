"""Card-fence normalization and retry-merge sanitization for Antigravity ACP replies."""

from __future__ import annotations

import json
import re

CARD_LANGUAGES = frozenset({
    "shopping",
    "products",
    "purchase-approval",
    "signet-connect",
    "signet-cron-mandate",
    "action-card",
    "job-card",
    "demo",
})

_TRUNCATED_NUMBER_RE = re.compile(r"^(?:-|(?:-?(?:0|[1-9][0-9]*)(?:\.[0-9]*)?(?:[eE][+-]?[0-9]*)?))$")
_JSON_NUMBER_RE = re.compile(r"-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?")


def _strip_cr(line: str) -> str:
    return line[:-1] if line.endswith("\r") else line


def _parse_fence_opener(line: str):
    content = _strip_cr(line)
    idx = 0
    spaces = 0
    while idx < len(content) and content[idx] == " " and spaces < 3:
        idx += 1
        spaces += 1
    indent = content[:idx]
    if idx >= len(content):
        return None
    ch = content[idx]
    if ch not in ("`", "~"):
        return None
    count = 0
    while idx < len(content) and content[idx] == ch:
        count += 1
        idx += 1
    if count < 3:
        return None
    info = content[idx:]
    if ch == "`" and "`" in info:
        return None
    parts = info.strip().split()
    lang = parts[0].lower() if parts else ""
    return (indent, ch, count, lang)


def _is_fence_closer(line: str, ch: str, min_len: int) -> bool:
    content = _strip_cr(line)
    idx = 0
    spaces = 0
    while idx < len(content) and content[idx] == " " and spaces < 3:
        idx += 1
        spaces += 1
    count = 0
    while idx < len(content) and content[idx] == ch:
        count += 1
        idx += 1
    if count < min_len:
        return False
    return all(c in (" ", "\t") for c in content[idx:])


def _find_closing_fence(lines: list[str], start: int, ch: str, min_len: int) -> int | None:
    for idx in range(start, len(lines)):
        if _is_fence_closer(lines[idx], ch, min_len):
            return idx
    return None


def _non_empty_str(value) -> str | None:
    if isinstance(value, str):
        cleaned = value.strip()
        if cleaned:
            return cleaned
    return None


def _is_valid_web_url(raw) -> bool:
    s = _non_empty_str(raw)
    if not s or len(s) > 2048:
        return False
    lower = s.lower()
    return lower.startswith("https://") or lower.startswith("http://")


def is_valid_card_block(language: str, body: str) -> bool:
    if language not in CARD_LANGUAGES:
        return False
    try:
        parsed = json.loads(body.strip())
    except (ValueError, TypeError):
        return False
    if language in ("shopping", "products"):
        items = parsed.get("items") if isinstance(parsed, dict) else parsed
        if not isinstance(items, list) or not items:
            return False
        for item in items:
            if (
                isinstance(item, dict)
                and _non_empty_str(item.get("title"))
                and _non_empty_str(item.get("price"))
                and _non_empty_str(item.get("summary"))
                and _is_valid_web_url(item.get("url"))
            ):
                return True
        return False
    if not isinstance(parsed, dict):
        return False
    if language == "purchase-approval":
        return bool(_non_empty_str(parsed.get("mandate_id") or parsed.get("mandateId")))
    if language == "signet-connect":
        return bool(_non_empty_str(
            parsed.get("integration")
            or parsed.get("integration_id")
            or parsed.get("integrationId")
            or parsed.get("provider")
        ))
    if language == "signet-cron-mandate":
        tools = parsed.get("allowed_tools") or parsed.get("allowedTools")
        return bool(
            _non_empty_str(parsed.get("job_id") or parsed.get("jobId"))
            and _non_empty_str(parsed.get("instruction"))
            and isinstance(tools, list)
            and any(_non_empty_str(t) for t in tools)
        )
    if language == "action-card":
        return bool(_non_empty_str(parsed.get("title")))
    if language == "job-card":
        return bool(_non_empty_str(parsed.get("name")) and _non_empty_str(parsed.get("schedule")))
    if language == "demo":
        return bool(_non_empty_str(parsed.get("title")))
    return False


def _card_identity(language: str, parsed) -> str | None:
    if not isinstance(parsed, dict):
        return None
    if language == "action-card":
        return _non_empty_str(parsed.get("card_id") or parsed.get("cardId") or parsed.get("id"))
    if language in ("job-card", "signet-cron-mandate"):
        return _non_empty_str(parsed.get("job_id") or parsed.get("jobId") or parsed.get("id"))
    if language == "purchase-approval":
        return _non_empty_str(parsed.get("mandate_id") or parsed.get("mandateId"))
    if language == "signet-connect":
        return _non_empty_str(
            parsed.get("integration")
            or parsed.get("integration_id")
            or parsed.get("integrationId")
            or parsed.get("provider")
        )
    if language == "demo":
        return _non_empty_str(parsed.get("demo_id") or parsed.get("demoId") or parsed.get("id"))
    return None


def _extract_balanced_json_prefix(lines: list[str], start: int, end: int, ch: str, min_len: int):
    first = start
    while first < end and not _strip_cr(lines[first]).strip():
        first += 1
    if first >= end:
        return None
    first_line = _strip_cr(lines[first])
    lead = len(first_line) - len(first_line.lstrip(" \t"))
    if lead >= len(first_line) or first_line[lead] not in ("{", "["):
        return None

    stack: list[str] = []
    in_string = False
    escaping = False

    for line_idx in range(first, end):
        content = _strip_cr(lines[line_idx])
        pos = lead if line_idx == first else 0
        while pos < len(content):
            c = content[pos]
            if in_string:
                if escaping:
                    escaping = False
                elif c == "\\":
                    escaping = True
                elif c == '"':
                    in_string = False
                pos += 1
                continue
            if c == '"':
                in_string = True
                pos += 1
                continue
            if c == "{":
                stack.append("}")
            elif c == "[":
                stack.append("]")
            elif c in ("}", "]"):
                if not stack or stack[-1] != c:
                    return None
                stack.pop()
                if not stack:
                    after = pos + 1
                    remainder = content[after:]
                    trimmed_rem = remainder.strip()
                    stuck_closer = bool(trimmed_rem) and _is_fence_closer(remainder, ch, min_len)
                    if trimmed_rem and not stuck_closer:
                        return None
                    json_lines = [_strip_cr(lines[i]) for i in range(first, line_idx)]
                    json_lines.append(content[:after])
                    return (json_lines, line_idx, stuck_closer)
            pos += 1
        if in_string:
            return None
    return None


class _JSONPrefixParser:
    def __init__(self):
        self.stack = ["expect_root"]

    def copy(self) -> "_JSONPrefixParser":
        clone = _JSONPrefixParser()
        clone.stack = list(self.stack)
        return clone

    @property
    def state(self) -> str:
        return self.stack[-1] if self.stack else "complete"

    @state.setter
    def state(self, value: str) -> None:
        if self.stack:
            self.stack[-1] = value
        else:
            self.stack.append(value)

    def _expects_value(self) -> bool:
        return self.state in ("object_expect_value", "array_expect_value_or_close", "array_expect_value")

    def _expects_key(self) -> bool:
        return self.state in ("object_expect_key_or_close", "object_expect_key")

    def _finish_value(self) -> None:
        if self.state == "object_expect_value":
            self.state = "object_expect_comma_or_close"
        elif self.state in ("array_expect_value_or_close", "array_expect_value"):
            self.state = "array_expect_comma_or_close"
        else:
            self.state = "complete"

    def step_line(self, line: str):
        pos = 0
        n = len(line)
        consumed = False
        while True:
            while pos < n and line[pos] in (" ", "\t"):
                pos += 1
            if pos >= n:
                return ("valid", pos, consumed)
            token_start = pos
            c = line[pos]
            if c == "{":
                if self.state != "expect_root" and not self._expects_value():
                    return ("mismatch", token_start, consumed)
                if self.state == "expect_root":
                    self.state = "complete"
                else:
                    self._finish_value()
                self.stack.append("object_expect_key_or_close")
                pos += 1
                consumed = True
                continue
            if c == "[":
                if self.state != "expect_root" and not self._expects_value():
                    return ("mismatch", token_start, consumed)
                if self.state == "expect_root":
                    self.state = "complete"
                else:
                    self._finish_value()
                self.stack.append("array_expect_value_or_close")
                pos += 1
                consumed = True
                continue
            if c == "}":
                if self.state not in ("object_expect_key_or_close", "object_expect_comma_or_close"):
                    return ("mismatch", token_start, consumed)
                self.stack.pop()
                pos += 1
                consumed = True
                continue
            if c == "]":
                if self.state not in ("array_expect_value_or_close", "array_expect_comma_or_close"):
                    return ("mismatch", token_start, consumed)
                self.stack.pop()
                pos += 1
                consumed = True
                continue
            if c == ":":
                if self.state != "object_expect_colon":
                    return ("mismatch", token_start, consumed)
                self.state = "object_expect_value"
                pos += 1
                consumed = True
                continue
            if c == ",":
                if self.state == "object_expect_comma_or_close":
                    self.state = "object_expect_key"
                elif self.state == "array_expect_comma_or_close":
                    self.state = "array_expect_value"
                else:
                    return ("mismatch", token_start, consumed)
                pos += 1
                consumed = True
                continue
            if c == '"':
                if not (self._expects_key() or self._expects_value()):
                    return ("mismatch", token_start, consumed)
                scan = pos + 1
                escaping = False
                closed = False
                while scan < n:
                    s = line[scan]
                    if escaping:
                        escaping = False
                    elif s == "\\":
                        escaping = True
                    elif s == '"':
                        closed = True
                        scan += 1
                        break
                    scan += 1
                if not closed:
                    return ("truncated_eol", token_start, consumed)
                if self._expects_key():
                    self.state = "object_expect_colon"
                else:
                    self._finish_value()
                pos = scan
                consumed = True
                continue
            if c == "-" or ("0" <= c <= "9"):
                if not self._expects_value():
                    return ("mismatch", token_start, consumed)
                match = _JSON_NUMBER_RE.match(line, pos)
                if match is None:
                    if _TRUNCATED_NUMBER_RE.fullmatch(line[pos:].strip()):
                        return ("truncated_eol", token_start, consumed)
                    return ("mismatch", token_start, consumed)
                self._finish_value()
                pos = match.end()
                consumed = True
                continue
            if c in ("t", "f", "n"):
                if not self._expects_value():
                    return ("mismatch", token_start, consumed)
                literal = "true" if c == "t" else ("false" if c == "f" else "null")
                rest = line[pos:]
                if rest.startswith(literal):
                    after = pos + len(literal)
                    if after == n or not (line[after].isalnum() or line[after] == "_"):
                        self._finish_value()
                        pos = after
                        consumed = True
                        continue
                elif literal.startswith(rest):
                    return ("truncated_eol", token_start, consumed)
                return ("mismatch", token_start, consumed)
            return ("mismatch", token_start, consumed)


def _strip_aborted_json_prefix(slice_lines: list[str]) -> list[str]:
    cursor = 0
    while cursor < len(slice_lines) and not _strip_cr(slice_lines[cursor]).strip():
        cursor += 1
    if cursor >= len(slice_lines):
        return []
    first = _strip_cr(slice_lines[cursor]).strip()
    if not first.startswith(("{", "[")):
        return list(slice_lines[cursor:])

    parser = _JSONPrefixParser()
    saw_blank_after_json = False

    for line_idx in range(cursor, len(slice_lines)):
        raw = _strip_cr(slice_lines[line_idx])
        if not raw.strip():
            saw_blank_after_json = True
            continue
        is_unindented = not raw.startswith((" ", "\t"))
        probe = parser.copy()
        status, pos, consumed = probe.step_line(raw)
        if status == "valid":
            if saw_blank_after_json and is_unindented and probe.state == "object_expect_colon":
                return list(slice_lines[line_idx:])
            parser = probe
            saw_blank_after_json = False
            if parser.state == "complete":
                nxt = line_idx + 1
                while nxt < len(slice_lines) and not _strip_cr(slice_lines[nxt]).strip():
                    nxt += 1
                return list(slice_lines[nxt:]) if nxt < len(slice_lines) else []
        elif status == "truncated_eol":
            if saw_blank_after_json and is_unindented and raw.startswith('"') and '":' not in raw:
                return list(slice_lines[line_idx:])
            nxt = line_idx + 1
            while nxt < len(slice_lines) and not _strip_cr(slice_lines[nxt]).strip():
                nxt += 1
            return list(slice_lines[nxt:]) if nxt < len(slice_lines) else []
        else:
            if not consumed or saw_blank_after_json:
                return list(slice_lines[line_idx:])
            tail = raw[pos:]
            return [tail, *slice_lines[line_idx + 1 :]]
    return []


def _find_first_recoverable_inner_card_opener(
    lines: list[str], start: int, scan_end: int, closing_idx: int | None
) -> int | None:
    inner_openers = []
    for idx in range(start, scan_end):
        opener = _parse_fence_opener(lines[idx])
        if opener is not None and opener[3] in CARD_LANGUAGES:
            inner_openers.append((idx, opener))
    if not inner_openers:
        return None

    for idx, (_indent, ch, length, lang) in reversed(inner_openers):
        if closing_idx is not None and _is_fence_closer(lines[closing_idx], ch, length):
            inner_end = closing_idx
        else:
            inner_end = _find_closing_fence(lines, idx + 1, ch, length)
            if inner_end is None:
                inner_end = len(lines)
        if inner_end < len(lines) and _is_fence_closer(lines[inner_end], ch, length):
            body = "\n".join(lines[idx + 1 : inner_end])
            if is_valid_card_block(lang, body):
                return inner_openers[0][0]
        balanced = _extract_balanced_json_prefix(lines, idx + 1, inner_end, ch, length)
        if balanced is not None and is_valid_card_block(lang, "\n".join(balanced[0])):
            return inner_openers[0][0]
    return None


def normalize_card_fences(text: str | None) -> str:
    """Repair interrupted, swallowed, or unclosed fenced Riptide UI-card blocks."""
    if not isinstance(text, str) or not text:
        return text or ""
    if "```" not in text and "~~~" not in text:
        return text

    lines = text.split("\n")
    output: list[str] = []
    did_modify = False
    index = 0

    while index < len(lines):
        line = lines[index]
        opener = _parse_fence_opener(line)
        if opener is None:
            output.append(line)
            index += 1
            continue

        indent, ch, length, lang = opener
        close_idx = _find_closing_fence(lines, index + 1, ch, length)

        if lang not in CARD_LANGUAGES:
            end = close_idx if close_idx is not None else len(lines) - 1
            output.extend(lines[index : end + 1])
            index = end + 1
            continue

        if close_idx is not None:
            body = "\n".join(lines[index + 1 : close_idx])
            if is_valid_card_block(lang, body):
                output.extend(lines[index : close_idx + 1])
                index = close_idx + 1
                continue

        scan_end = close_idx if close_idx is not None else len(lines)

        balanced = _extract_balanced_json_prefix(lines, index + 1, scan_end, ch, length)
        if balanced is not None and is_valid_card_block(lang, "\n".join(balanced[0])):
            json_lines, end_line_idx, stuck_closer = balanced
            output.append(line)
            output.extend(json_lines)
            output.append(indent + ch * length)
            did_modify = True
            if (
                not stuck_closer
                and close_idx is not None
                and close_idx > end_line_idx
                and not any(_parse_fence_opener(lines[i]) is not None for i in range(end_line_idx + 1, close_idx))
            ):
                output.extend(lines[end_line_idx + 1 : close_idx])
                index = close_idx + 1
            else:
                index = end_line_idx + 1
            continue

        inner_open_idx = _find_first_recoverable_inner_card_opener(lines, index + 1, scan_end, close_idx)
        if inner_open_idx is not None:
            recovered_prose = _strip_aborted_json_prefix(lines[index + 1 : inner_open_idx])
            if recovered_prose:
                needs_sep = bool(output) and bool(_strip_cr(output[-1]).strip())
                starts_blank = not _strip_cr(recovered_prose[0]).strip()
                if needs_sep and not starts_blank:
                    output.append("")
                output.extend(recovered_prose)
            did_modify = True
            index = inner_open_idx
            continue

        end = close_idx if close_idx is not None else len(lines) - 1
        output.extend(lines[index : end + 1])
        index = end + 1

    return "\n".join(output) if did_modify else text


def extract_valid_cards(text: str | None) -> list[tuple[str, str, object, str | None, bool]]:
    """Return `(language, body, parsed, identity, has_prose_before)` for each valid card block."""
    if not isinstance(text, str) or not text:
        return []
    normalized = normalize_card_fences(text)
    lines = normalized.split("\n")
    cards = []
    seen_prose = False
    index = 0
    while index < len(lines):
        opener = _parse_fence_opener(lines[index])
        if opener is None:
            if _strip_cr(lines[index]).strip():
                seen_prose = True
            index += 1
            continue
        _indent, ch, length, lang = opener
        close_idx = _find_closing_fence(lines, index + 1, ch, length)
        if close_idx is None:
            break
        if lang in CARD_LANGUAGES:
            body = "\n".join(lines[index + 1 : close_idx])
            if is_valid_card_block(lang, body):
                parsed = json.loads(body.strip())
                cards.append((lang, body, parsed, _card_identity(lang, parsed), seen_prose))
        index = close_idx + 1
    return cards


def trailing_unclosed_fence(text: str | None):
    """If `text` ends inside an unclosed code fence, return its metadata and preceding prose."""
    if not isinstance(text, str) or not text:
        return None
    lines = text.split("\n")
    index = 0
    while index < len(lines):
        opener = _parse_fence_opener(lines[index])
        if opener is None:
            index += 1
            continue
        indent, ch, length, lang = opener
        close_idx = _find_closing_fence(lines, index + 1, ch, length)
        if close_idx is None:
            prose_before = "\n".join(lines[:index]).rstrip()
            body = "\n".join(lines[index + 1 :])
            return {
                "open_idx": index,
                "indent": indent,
                "char": ch,
                "length": length,
                "language": lang,
                "body": body,
                "prose_before": prose_before,
            }
        index = close_idx + 1
    return None


def _aborted_body_matches_card(aborted_body: str, card_body: str, card_identity: str | None) -> bool:
    aborted_stripped = aborted_body.strip()
    if not aborted_stripped:
        return True
    if card_identity and f'"{card_identity}"' in aborted_stripped:
        return True
    card_stripped = card_body.strip()
    if card_stripped.startswith(aborted_stripped):
        return True
    # Compare whitespace-collapsed prefixes in case formatting differed slightly.
    compact_aborted = re.sub(r"\s+", " ", aborted_stripped)
    compact_card = re.sub(r"\s+", " ", card_stripped)
    return len(compact_aborted) >= 8 and compact_card.startswith(compact_aborted)


def sanitize_prior_retry_text(prior_text: str | None, final_text: str | None) -> str:
    """Prevent an unclosed fence from an aborted retry attempt from corrupting the final reply."""
    if not isinstance(prior_text, str) or not prior_text.strip():
        return ""
    unclosed = trailing_unclosed_fence(prior_text)
    if unclosed is None:
        return prior_text

    lang = unclosed["language"]
    body = unclosed["body"]
    prose_before = unclosed["prose_before"]
    closer = unclosed["indent"] + unclosed["char"] * unclosed["length"]

    if lang in CARD_LANGUAGES:
        final_cards = extract_valid_cards(final_text)
        matching_card = next(
            (
                card for card in final_cards
                if card[0] == lang and _aborted_body_matches_card(body, card[1], card[3])
            ),
            None,
        )
        if matching_card is not None:
            # The retry cleanly regenerated this same card. If the retry also wrote its own
            # lead-in prose, drop the aborted attempt's intro too to avoid duplicated openings.
            has_final_prose_before_card = matching_card[4]
            if has_final_prose_before_card:
                return ""
            return prose_before
        if is_valid_card_block(lang, body):
            return prior_text.rstrip() + "\n" + closer
        return prose_before

    # Ordinary non-card code block interrupted mid-fence: close it so it cannot swallow final_text.
    return prior_text.rstrip() + "\n" + closer
