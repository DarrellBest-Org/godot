"""One error type for every interface, so the CLI and the MCP server report failures the same way."""

from __future__ import annotations

from typing import Any


class AaaError(Exception):
    """A failure with a stable machine-readable code, a message a person can act on, and evidence."""

    def __init__(self, code: str, message: str, **details: Any) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.details = details

    def to_dict(self) -> dict[str, Any]:
        return {"ok": False, "error": {"code": self.code, "message": self.message, **self.details}}
