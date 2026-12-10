"""Pure domain entities, value objects, and invariants for AI Board."""

from __future__ import annotations

from dataclasses import dataclass
import hashlib
import re
from typing import Any


# Pipe workflow constants
REPORT_KINDS = ("progress", "blocked", "done")
TASK_STATUSES = ("draft", "queued", "running", "waiting_review", "review", "blocked", "done")
STATUS_NAMES = {
    "draft": "draft",
    "to-do": "queued",
    "in-progress": "running",
    "waiting-for-review": "waiting_review",
    "review": "review",
    "done": "done",
    "blocked": "blocked",
}

# Live worker telemetry constants
LIVE_STATES = ("idle", "thinking", "running_tool", "unknown")
PULSE_EVENTS = ("pre_tool", "post_tool", "stop")
THOUGHT_KINDS = ("thinking", "tool_start", "tool_done", "assistant_note")
VERDICTS = ("BUSY", "IDLE", "UNKNOWN")
SUPPORTED_JOURNAL_CLIENTS = ("claude", "codex", "kimi", "qwen", "antigravity")

MAX_THOUGHT_SUMMARY_CHARS = 400
MAX_ACTIVE_TOOL_CHARS = 120
MAX_THOUGHTS_PER_MEMBER = 100
JOURNAL_TAIL_BYTES = 64 * 1024

_RECEIPT_RE = re.compile(r"([1-9][0-9]*)\.([1-9][0-9]*)")
_SESSION_HANDLE_RE = re.compile(r"A-[a-f0-9]{16}")


def clean_line(value: str, field: str) -> str:
    """Validate single-line printable non-empty text."""
    if not value or not value.strip() or any(ord(ch) < 32 or 127 <= ord(ch) < 160 for ch in value):
        raise ValueError(f"{field} must contain printable, non-empty text on one line")
    return value.strip()


def validate_body(value: str, *, allow_empty: bool = False) -> str:
    """Validate multi-line Markdown task or report body text."""
    if "\x00" in value or (not allow_empty and not value.strip()):
        raise ValueError("provide non-empty task or report text")
    return value


def validate_page(after: int, limit: int) -> None:
    if after < 0 or not 1 <= limit <= 100:
        raise ValueError("use a non-negative cursor and a limit of 1 to 100")


def validate_wait(wait: float) -> None:
    if not 0 <= wait <= 300:
        raise ValueError("wait must be between 0 and 300 seconds")


def clip_text(value: Any, max_chars: int) -> str:
    """Collapse whitespace and clip cleanly so len(result) <= max_chars."""
    if not isinstance(value, str) or max_chars <= 0:
        return ""
    cleaned = " ".join(value.split())
    if len(cleaned) <= max_chars:
        return cleaned
    if max_chars <= 3:
        return cleaned[:max_chars]
    return cleaned[: max_chars - 3].rstrip() + "..."


def compute_source_hash(*parts: str) -> str:
    """Return a stable SHA-256 hex digest for deduplicating telemetry events."""
    digest = hashlib.sha256()
    for part in parts:
        digest.update(part.encode("utf-8", errors="replace"))
        digest.update(b"\x1f")
    return digest.hexdigest()


def is_session_handle(value: str) -> bool:
    return bool(_SESSION_HANDLE_RE.fullmatch(value))


@dataclass(frozen=True)
class TaskReceipt:
    """Immutable TASK.ATTEMPT work receipt."""

    task_id: int
    attempt: int

    @classmethod
    def parse(cls, value: str) -> "TaskReceipt":
        match = _RECEIPT_RE.fullmatch(value)
        if not match:
            raise ValueError("use a TASK.ATTEMPT receipt")
        return cls(task_id=int(match[1]), attempt=int(match[2]))

    def __str__(self) -> str:
        return f"{self.task_id}.{self.attempt}"


@dataclass(frozen=True)
class SessionIdentity:
    """Human- and machine-readable identity of a bound agent session."""

    vendor: str
    session_name: str
    session_id: str

    @property
    def label(self) -> str:
        return f"{self.vendor} ({self.session_name}) | {self.session_id}"


@dataclass(frozen=True)
class ThoughtEntry:
    """One compact, deduplicated worker progress or reasoning record."""

    id: int
    member_id: str
    task_id: int | None
    kind: str
    summary: str
    created_at: str
    source_hash: str = ""

    def to_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "task_id": self.task_id,
            "kind": self.kind,
            "summary": self.summary,
            "created_at": self.created_at,
        }


@dataclass(frozen=True)
class WorkerTelemetrySnapshot:
    """Live worker state and incremental thought page returned by agent peek / MCP."""

    member_id: str
    pipe_id: str
    session_id: str
    vendor: str
    session_name: str
    task_id: int | None
    verdict: str
    live_state: str
    active_tool: str | None
    last_activity_at: str | None
    seconds_since_update: int | None
    latest_cursor: int
    thoughts: tuple[ThoughtEntry, ...]

    def to_dict(self) -> dict[str, Any]:
        return {
            "member_id": self.member_id,
            "pipe_id": self.pipe_id,
            "session_id": self.session_id,
            "vendor": self.vendor,
            "session_name": self.session_name,
            "task_id": self.task_id,
            "verdict": self.verdict,
            "live_state": self.live_state,
            "active_tool": self.active_tool,
            "last_activity_at": self.last_activity_at,
            "seconds_since_update": self.seconds_since_update,
            "latest_cursor": self.latest_cursor,
            "thoughts": [entry.to_dict() for entry in self.thoughts],
        }
