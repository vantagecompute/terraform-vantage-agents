# Copyright 2026 Vantage Compute Corporation
# Licensed under the Apache License, Version 2.0 (see LICENSE).
"""A small JSON-over-HTTP helper on urllib, so the reconciler needs no third-party package."""

from __future__ import annotations

import base64
import json
import urllib.error
import urllib.parse
import urllib.request
from typing import Any


class HttpError(Exception):
    """A non-2xx answer, with its status and the start of its body."""

    def __init__(self, method: str, url: str, status: int, body: str) -> None:
        detail = " ".join(body.split())[:200]
        super().__init__(f"{method} {url} -> {status}" + (f": {detail}" if detail else ""))
        self.status = status


class CredentialRejected(HttpError):
    """401 or 403: the credential is wrong, revoked or lacks the permission."""


class Http:
    """JSON requests against one base URL with one credential."""

    def __init__(
        self,
        base_url: str,
        *,
        bearer: str | None = None,
        basic: tuple[str, str] | None = None,
        timeout: float = 30.0,
    ) -> None:
        self._base = base_url.rstrip("/")
        self._timeout = timeout
        self._headers = {"Accept": "application/json"}
        if bearer:
            self._headers["Authorization"] = f"Bearer {bearer}"
        elif basic:
            pair = base64.b64encode(f"{basic[0]}:{basic[1]}".encode()).decode()
            self._headers["Authorization"] = f"Basic {pair}"

    def request(
        self,
        method: str,
        path: str,
        *,
        params: dict[str, Any] | None = None,
        json_body: Any = None,
        form: dict[str, str] | None = None,
        allow: tuple[int, ...] = (),
    ) -> tuple[int, Any]:
        """Send one request; return ``(status, parsed JSON or None)``.

        Statuses in ``allow`` are returned instead of raised, for the calls whose 404 or 409 is
        an ordinary answer.
        """
        url = self._base + path
        if params:
            url += "?" + urllib.parse.urlencode(params)
        headers = dict(self._headers)
        data = None
        if json_body is not None:
            data = json.dumps(json_body).encode()
            headers["Content-Type"] = "application/json"
        elif form is not None:
            data = urllib.parse.urlencode(form).encode()
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=self._timeout) as resp:  # noqa: S310 (fixed hosts)
                return resp.status, _parse(resp.read())
        except urllib.error.HTTPError as err:
            body = err.read().decode("utf-8", "replace")
            if err.code in allow:
                return err.code, _parse(body.encode())
            cls = CredentialRejected if err.code in (401, 403) else HttpError
            raise cls(method, path, err.code, body) from None


def _parse(raw: bytes) -> Any:
    if not raw:
        return None
    try:
        return json.loads(raw)
    except ValueError:
        return None
