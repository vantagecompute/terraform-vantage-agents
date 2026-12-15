# Copyright 2026 Vantage Compute Corporation
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

"""Allocated CPUs and GPUs per user, account and GPU use, as Prometheus metrics.

slurmctld's own OpenMetrics (``/metrics/jobs-users-accts``) sums the allocation of every running
job per user and, separately, per account. That loses two things the Vantage usage breakdown
needs:

* which CPUs belong to jobs that hold a GPU. A Kubernetes pod is billed at the GPU class factor
  only when it requests a GPU, so a user running a CPU job and a GPU job at the same time must
  have the two apart; with the totals, every CPU of that user would take the GPU factor;
* which user ran in which account, so a team's total is the sum of its users.

This module reads every running job (``squeue --json``, the same data ``squeue`` shows) and
serves, on its own port::

    vantage_slurm_alloc_cpus{username, account, gpu="true"|"false"}  CPUs allocated
    vantage_slurm_alloc_gpus{username, account}                      GPUs allocated
    vantage_slurm_alloc_jobs{username, account, gpu="true"|"false"}  running jobs
    vantage_slurm_alloc_up                                           1 if the last read worked

It only counts; the class factor, the team of an account and the VCU are the metering's business.
A job holds a GPU when its allocated TRES name ``gres/gpu``; a multi-node job that holds one on
some of its nodes counts all its CPUs as GPU CPUs, as a pod would.

The file is self-contained (standard library only) so the charm copies it alone to the host and
runs it as the ``slurm`` user, which sees every job. Reads are cached for ``--ttl`` seconds: every
scrape, from each Prometheus, would otherwise be one RPC to slurmctld.
"""

from __future__ import annotations

import argparse
import json
import logging
import os
import socket
import subprocess
import sys
import threading
import time
from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

logger = logging.getLogger(__name__)

PORT = 9799
SERVICE = "vantage-slurm-alloc-exporter.service"
INSTALL_DIR = Path("/opt/vantage-slurm-alloc-exporter")
SCRIPT_NAME = "vantage_slurm_alloc_exporter.py"
UNIT_DIR = Path("/etc/systemd/system")
SQUEUE = "/usr/local/bin/squeue"
DEFAULT_TTL = 30.0
SQUEUE_TIMEOUT = 25.0

_GPU_TRES = "gres/gpu"

Key = tuple[str, str, bool]


@dataclass
class Allocation:
    """What one (user, account, holds a GPU) group of running jobs has allocated."""

    cpus: int = 0
    gpus: int = 0
    jobs: int = 0


def _number(value: Any) -> int:
    """An int from a plain number or a data_parser ``{"set", "infinite", "number"}`` object."""
    if isinstance(value, Mapping):
        if not value.get("set", True) or value.get("infinite"):
            return 0
        value = value.get("number", 0)
    try:
        return max(0, int(value))
    except (TypeError, ValueError):
        return 0


def _gres_count(entry: str) -> int:
    """The count of one ``gres_detail`` entry: ``gpu:a100:2(IDX:0-1)`` or ``gpu:2`` -> 2."""
    name = entry.split("(", 1)[0]
    parts = name.split(":")
    if parts[0] != "gpu" or len(parts) < 2:
        return 0
    try:
        return max(0, int(parts[-1]))
    except ValueError:
        return 0


def job_gpus(job: Mapping[str, Any]) -> int:
    """GPUs allocated to a job.

    From ``tres_alloc_str`` (``cpu=8,mem=16G,node=1,gres/gpu=2``): the untyped ``gres/gpu`` when
    it is there, else the sum of the typed ones (``gres/gpu:a100=2``). ``gres/gpu`` is in
    ``AccountingStorageTRES`` on every vantage-slurmctld (``gpu_accounting``); ``gres_detail``,
    one entry per node, covers a controller where it is not.
    """
    untyped = typed = 0
    for item in str(job.get("tres_alloc_str") or "").split(","):
        name, _, count = item.partition("=")
        if name == _GPU_TRES:
            untyped = _number(count)
        elif name.startswith(f"{_GPU_TRES}:"):
            typed += _number(count)
    if untyped or typed:
        return untyped or typed
    return sum(_gres_count(str(entry)) for entry in job.get("gres_detail") or [])


def job_cpus(job: Mapping[str, Any]) -> int:
    """CPUs allocated to a running job: ``job_resources.cpus``, else the job's ``cpus``."""
    resources = job.get("job_resources")
    if isinstance(resources, Mapping):
        cpus = _number(resources.get("cpus"))
        if cpus:
            return cpus
    return _number(job.get("cpus"))


def _running(job: Mapping[str, Any]) -> bool:
    state = job.get("job_state")
    states = state if isinstance(state, list) else [state]
    return "RUNNING" in states


def aggregate(document: Mapping[str, Any]) -> dict[Key, Allocation]:
    """Group the running jobs of a ``squeue --json`` document by user, account and GPU use."""
    groups: dict[Key, Allocation] = {}
    for job in document.get("jobs") or []:
        if not isinstance(job, Mapping) or not _running(job):
            continue
        user = str(job.get("user_name") or "")
        if not user:
            continue
        account = str(job.get("account") or "")
        gpus = job_gpus(job)
        group = groups.setdefault((user, account, gpus > 0), Allocation())
        group.cpus += job_cpus(job)
        group.gpus += gpus
        group.jobs += 1
    return groups


def _label(value: str) -> str:
    return value.replace("\\", "\\\\").replace("\n", "\\n").replace('"', '\\"')


def render(groups: Mapping[Key, Allocation], up: bool) -> str:
    """The Prometheus text exposition, sorted so an unchanged allocation reads the same."""
    lines = [
        "# HELP vantage_slurm_alloc_cpus CPUs allocated to running jobs, per user, account and GPU use.",
        "# TYPE vantage_slurm_alloc_cpus gauge",
    ]
    ordered = sorted(groups.items())
    for (user, account, gpu), alloc in ordered:
        lines.append(
            f'vantage_slurm_alloc_cpus{{username="{_label(user)}",account="{_label(account)}",'
            f'gpu="{str(gpu).lower()}"}} {alloc.cpus}'
        )
    lines += [
        "# HELP vantage_slurm_alloc_gpus GPUs allocated to running jobs, per user and account.",
        "# TYPE vantage_slurm_alloc_gpus gauge",
    ]
    for (user, account, gpu), alloc in ordered:
        if gpu:
            lines.append(
                f'vantage_slurm_alloc_gpus{{username="{_label(user)}",account="{_label(account)}"}} '
                f"{alloc.gpus}"
            )
    lines += [
        "# HELP vantage_slurm_alloc_jobs Running jobs, per user, account and GPU use.",
        "# TYPE vantage_slurm_alloc_jobs gauge",
    ]
    for (user, account, gpu), alloc in ordered:
        lines.append(
            f'vantage_slurm_alloc_jobs{{username="{_label(user)}",account="{_label(account)}",'
            f'gpu="{str(gpu).lower()}"}} {alloc.jobs}'
        )
    lines += [
        "# HELP vantage_slurm_alloc_up 1 if the last read of the running jobs worked, else 0.",
        "# TYPE vantage_slurm_alloc_up gauge",
        f"vantage_slurm_alloc_up {1 if up else 0}",
    ]
    return "\n".join(lines) + "\n"


def read_squeue(squeue: str = SQUEUE, timeout: float = SQUEUE_TIMEOUT) -> dict[str, Any]:
    """Run ``squeue --json`` for the running jobs and return the parsed document."""
    out = subprocess.run(
        [squeue, "--json", "--states=RUNNING"],
        check=True,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    return json.loads(out.stdout)


@dataclass
class Collector:
    """The rendered metrics, read again at most every ``ttl`` seconds.

    A failed read serves ``vantage_slurm_alloc_up 0`` and no allocation: the metering then knows
    the figures are missing rather than zero.
    """

    read: Callable[[], Mapping[str, Any]]
    ttl: float = DEFAULT_TTL
    clock: Callable[[], float] = time.monotonic
    _text: str = ""
    _at: float = float("-inf")
    _lock: threading.Lock = field(default_factory=threading.Lock)

    def metrics(self) -> str:
        with self._lock:
            now = self.clock()
            if not self._text or now - self._at >= self.ttl:
                try:
                    self._text = render(aggregate(self.read()), up=True)
                except Exception as err:  # noqa: BLE001 - any failure is a failed read
                    logger.warning("reading the running jobs failed: %s", err)
                    self._text = render({}, up=False)
                self._at = now
            return self._text


def _handler(collector: Collector) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:  # noqa: N802 - http.server's name
            if self.path.split("?", 1)[0] not in ("/metrics", "/"):
                self.send_error(404)
                return
            body = collector.metrics().encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
            return  # one line per scrape would flood the journal

    return Handler


def serve(listen: str, collector: Collector) -> ThreadingHTTPServer:
    """An HTTP server for ``host:port`` that answers ``/metrics`` from ``collector``."""
    host, _, port = listen.rpartition(":")
    host = host.strip("[]")
    server_class = ThreadingHTTPServer
    if ":" in host:

        class _V6(ThreadingHTTPServer):
            address_family = socket.AF_INET6

        server_class = _V6
    return server_class((host, int(port)), _handler(collector))


def main(argv: Iterable[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--listen", default=f"0.0.0.0:{PORT}", help="host:port to serve on")
    parser.add_argument("--squeue", default=SQUEUE, help="squeue binary")
    parser.add_argument("--ttl", type=float, default=DEFAULT_TTL, help="seconds a read is reused")
    args = parser.parse_args(list(argv) if argv is not None else None)
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
    collector = Collector(read=lambda: read_squeue(args.squeue), ttl=args.ttl)
    server = serve(args.listen, collector)
    logger.info("serving the Slurm allocation on %s", args.listen)
    server.serve_forever()
    return 0


# ---------------------------------------------------------------------------------------------
# Install, for the vantage-slurmctld charm (runs as root in the charm's hooks).
# ---------------------------------------------------------------------------------------------


def unit_file(listen: str, python: str = "/usr/bin/python3") -> str:
    """The systemd unit: the ``slurm`` user (SlurmUser sees every job), read-only system."""
    return (
        "[Unit]\n"
        "Description=Vantage Slurm allocation exporter (CPUs and GPUs per user and account)\n"
        "After=network-online.target slurmctld.service\n"
        "Wants=network-online.target\n"
        "\n"
        "[Service]\n"
        "Type=simple\n"
        "User=slurm\n"
        "Group=slurm\n"
        f"ExecStart={python} {INSTALL_DIR / SCRIPT_NAME} --listen {listen} --squeue {SQUEUE}\n"
        "Restart=on-failure\n"
        "RestartSec=10s\n"
        "NoNewPrivileges=true\n"
        "ProtectSystem=strict\n"
        "ProtectHome=true\n"
        "PrivateTmp=true\n"
        "\n"
        "[Install]\n"
        "WantedBy=multi-user.target\n"
    )


def _write_if_changed(path: Path, content: str, mode: int) -> bool:
    if path.exists() and path.read_text() == content:
        return False
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp")
    tmp.write_text(content)
    os.chmod(tmp, mode)
    os.replace(tmp, path)
    return True


def install(listen: str, run: Callable[..., Any] = subprocess.run) -> bool:
    """Copy this file to the host, write the unit, and (re)start the service when either changed.

    Returns True if anything changed. ``run`` is ``subprocess.run``, swapped in tests.
    """
    source = Path(__file__).read_text()
    changed = _write_if_changed(INSTALL_DIR / SCRIPT_NAME, source, 0o644)
    unit_changed = _write_if_changed(UNIT_DIR / SERVICE, unit_file(listen), 0o644)
    if unit_changed:
        run(["systemctl", "daemon-reload"], check=True)
    run(["systemctl", "enable", SERVICE], check=True)
    if changed or unit_changed:
        run(["systemctl", "restart", SERVICE], check=True)
    else:
        run(["systemctl", "start", SERVICE], check=True)
    return changed or unit_changed


def target(address: str) -> str:
    """The ``host:port`` the exporter serves on for a bind address (IPv6 in brackets)."""
    return f"[{address}]:{PORT}" if ":" in address else f"{address}:{PORT}"


if __name__ == "__main__":
    sys.exit(main())
