"""A live Textual console for the Copilot bridge.

Run it through ``python app.py`` (the default when stdout is a terminal), or set
``COPILOT_TUI=0`` to keep the old plain/headless console. The dashboard owns the
terminal and runs uvicorn on a background thread; ``q`` quits and shuts the
server down.
"""

from __future__ import annotations

import json
import os
import threading
import time
from typing import Any, Iterable, List, Optional

from rich.text import Text
from textual.app import App, ComposeResult
from textual.containers import Horizontal, Vertical
from textual.css.query import NoMatches
from textual.screen import Screen
from textual.widgets import Button, DataTable, Digits, ProgressBar, RichLog, Static

from .config import MODEL_NAME, RATE_LIMIT_RPM
from .metrics import metrics

SPINNER = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"
BLOCKS = "▁▂▃▄▅▆▇█"
LEVEL_STYLE = {
    "error": "bold red",
    "warn": "bold yellow",
    "success": "green",
    "request": "cyan",
    "info": "dim",
}
STATUS_STYLE = {
    "running": "yellow",
    "ok": "green",
    "error": "red",
    "rate_limited": "magenta",
}

HELP_TEXT = """[bold bright_cyan]COPILOT BRIDGE · HELP[/bold bright_cyan]

[bold]q[/bold]            Quit (stops the bridge)
[bold]c[/bold]            Clear the activity log
[bold]r[/bold]            Reset all metrics
[bold]l[/bold]            Return to the live exchange
[bold]t[/bold]            Toggle colour theme
[bold]e[/bold]            Export stats to session/dashboard_stats.json
[bold]y[/bold]            Copy the displayed response
[bold]?[/bold] / [bold]F1[/bold]       This help
[bold]Esc[/bold]          Close this help

[dim]Click a request row to pin its full sent/received exchange.
The ↻ button in TOKENS re-counts the last exchange.
The ↻ auth button refreshes the Copilot session token.[/dim]
"""


class HelpScreen(Screen):
    BINDINGS = [
        ("escape", "app.pop_screen", "Close"),
        ("question_mark", "app.pop_screen", "Close"),
    ]

    def compose(self) -> ComposeResult:
        yield Static(HELP_TEXT, id="help-box")


def _fmt_uptime(seconds: float) -> str:
    seconds = max(0, int(seconds))
    h, rem = divmod(seconds, 3600)
    m, s = divmod(rem, 60)
    return f"{h:02d}:{m:02d}:{s:02d}" if h else f"{m:02d}:{s:02d}"


def _fmt_latency(seconds: Optional[float]) -> str:
    return f"{seconds:.2f}s" if seconds is not None else "—"


def _fmt_auth(seconds: Optional[float]) -> str:
    if seconds is None:
        return "?"
    seconds = max(0, int(seconds))
    if seconds <= 0:
        return "expired"
    h, rem = divmod(seconds, 3600)
    m, _ = divmod(rem, 60)
    return f"{h}h {m:02d}m" if h else f"{m}m"


def _short_cid(cid: str) -> str:
    return (cid or "-")[:8]


def _fmt_tokens(n: int) -> str:
    n = int(n or 0)
    if n >= 1_000_000:
        return f"{n / 1_000_000:.1f}m"
    if n >= 1000:
        return f"{n / 1000:.1f}k"
    return str(n)


def _fmt_tps(value: float) -> str:
    if value >= 1000:
        return f"{value / 1000:.1f}k"
    return f"{value:.1f}"


def _sparkline(values: Iterable[float], width: int, style: str) -> Text:
    """A one-line block sparkline, resampled to ``width`` columns."""
    vals: List[float] = [float(v or 0) for v in values]
    width = max(8, width)
    if not vals:
        vals = [0.0]
    if len(vals) > width:
        step = len(vals) / width
        out = [
            max(vals[int(i * step):max(int(i * step) + 1, int((i + 1) * step))] or [0.0])
            for i in range(width)
        ]
    else:
        out = vals + [0.0] * (width - len(vals))
    hi = max(out) or 1.0
    chars = "".join(
        BLOCKS[min(len(BLOCKS) - 1, int((v / hi) * (len(BLOCKS) - 1)))]
        for v in out
    )
    return Text(chars, style=style, no_wrap=True)


def _rate_style(avg: float) -> str:
    if avg and avg >= 5:
        return "red"
    if avg >= 2:
        return "yellow"
    return "cyan"


class BridgeDashboard(App):
    CSS_PATH = "dashboard.tcss"
    TITLE = "Copilot Bridge"
    SUB_TITLE = "MCP console"
    BINDINGS = [
        ("q", "quit", "Quit"),
        ("c", "clear_log", "Clear log"),
        ("r", "reset_stats", "Reset stats"),
        ("l", "live_exchange", "Live"),
        ("t", "toggle_theme", "Theme"),
        ("e", "export_stats", "Export"),
        ("y", "copy_response", "Copy"),
        ("question_mark", "show_help", "Help"),
        ("f1", "show_help", "Help"),
    ]

    def __init__(self, asgi_app, host: str, port: int, serve: bool = True):
        super().__init__()
        self._asgi_app = asgi_app
        self._host = host
        self._port = port
        self._serve = serve
        self._uvicorn = None
        self._thread: Optional[threading.Thread] = None
        self._pulse = 0
        self._spin = 0
        self._last_status: Optional[dict[str, Any]] = None
        self._sent_sig = None
        self._recv_sig = None
        self._pinned_rid: Optional[str] = None
        self._auth_refreshing = False

    # -- composition -------------------------------------------------------
    def compose(self) -> ComposeResult:
        with Horizontal(id="hero"):
            yield Static("COPILOT BRIDGE", id="title")
            yield Static("● CONNECTING", id="hero-status")
            yield Static("", id="hero-meta")

        with Horizontal(id="stats"):
            for key, label in (
                ("requests", "REQUESTS"),
                ("active", "ACTIVE"),
                ("done", "COMPLETED"),
                ("errors", "ERRORS"),
                ("latency", "AVG LATENCY"),
                ("tokens", "TOKENS ↑/↓"),
            ):
                with Vertical(classes="stat-card", id=f"card-{key}"):
                    if key == "tokens":
                        with Horizontal(classes="stat-head"):
                            yield Static(label, classes="stat-label")
                            yield Button(
                                "↻",
                                id="refresh-tokens",
                                classes="mini-button",
                                compact=True,
                                flat=True,
                                tooltip="Re-count the last exchange tokens",
                            )
                        yield Static("—", classes="stat-value tokens", id="stat-tokens")
                    else:
                        yield Static(label, classes="stat-label")
                        if key == "latency":
                            yield Static("—", classes="stat-value", id="stat-latency")
                        else:
                            yield Digits("0", classes="stat-value", id=f"stat-{key}")

        with Horizontal(id="graphs"):
            with Vertical(classes="graph-panel", id="rate-panel"):
                yield Static("REQUEST RATE · LAST 60s", classes="graph-title")
                yield Static("", id="rate-spark", classes="spark")
            with Vertical(classes="graph-panel", id="latency-panel"):
                yield Static("LATENCY · LAST 30 TURNS", classes="graph-title")
                yield Static("", id="latency-spark", classes="spark")
            with Vertical(classes="graph-panel", id="limit-panel"):
                yield Static("PERFORMANCE", classes="graph-title", id="perf-title")
                yield ProgressBar(
                    total=max(1.0, float(RATE_LIMIT_RPM or 1)),
                    show_percentage=False,
                    show_eta=False,
                    id="rate-bar",
                )
                yield Static("", id="perf-ttft", classes="perf-line")
                yield Static("", id="perf-latency", classes="perf-line")
                yield Static("", id="perf-status", classes="perf-line")
                yield Static("", id="perf-tools", classes="perf-line")

        with Horizontal(id="main"):
            with Vertical(id="left-col"):
                with Vertical(id="requests-wrap", classes="panel"):
                    yield Static("RECENT REQUESTS", classes="panel-title")
                    yield DataTable(id="requests", zebra_stripes=True, cursor_type="row")
                with Vertical(id="sent-wrap", classes="panel"):
                    yield Static("SENT TO COPILOT", classes="panel-title", id="sent-title")
                    yield RichLog(
                        id="sent", highlight=False, markup=False, wrap=True,
                        max_lines=400, min_width=0,
                    )
            with Vertical(id="right-col"):
                with Vertical(id="received-wrap", classes="panel"):
                    yield Static(
                        "RECEIVED FROM COPILOT", classes="panel-title", id="received-title"
                    )
                    yield RichLog(
                        id="received", highlight=False, markup=False, wrap=True,
                        max_lines=400, min_width=0,
                    )
                with Vertical(id="activity-wrap", classes="panel"):
                    yield Static("ACTIVITY", classes="panel-title")
                    yield RichLog(
                        id="activity",
                        highlight=True,
                        markup=True,
                        wrap=True,
                        max_lines=600,
                        min_width=0,
                    )

        with Horizontal(id="statusbar"):
            yield Static("", id="status-upstream")
            yield Static("", id="status-queue")
            yield Static("", id="status-error")
            yield Static("", id="status-mcp")
            yield Static("", id="status-auth")
            yield Button(
                "↻",
                id="refresh-auth",
                classes="mini-button",
                compact=True,
                flat=True,
                tooltip="Refresh the Copilot session token",
            )
            yield Static("q quit · l live · ? help", id="status-hint")

    # -- lifecycle ---------------------------------------------------------
    def on_mount(self) -> None:
        metrics.tui_active = True
        try:
            self.theme = "textual-dark"  # type: ignore[attr-defined]
        except Exception:
            pass
        table = self.query_one("#requests", DataTable)
        table.add_column("TIME", key="time", width=8)
        table.add_column("CONVO", key="convo", width=8)
        table.add_column("PROMPT", key="prompt", width=25)
        table.add_column("STATUS", key="status", width=10)
        table.add_column("LAT", key="latency", width=6)
        table.add_column("TOK", key="tokens", width=8)
        self._write_log(time.time(), "dashboard ready — waiting for traffic", "success")
        if self._serve:
            self._start_server()
        self.set_interval(0.20, self.refresh_dashboard)
        self.set_interval(0.50, self.refresh_exchange)
        self.set_interval(1.0, self.refresh_table)
        self.set_interval(2.0, self.refresh_mcp)
        self.set_interval(0.12, self.animate)
        self.refresh_mcp()

    def on_unmount(self) -> None:
        metrics.tui_active = False
        if self._uvicorn is not None:
            self._uvicorn.should_exit = True
        if self._thread is not None and self._thread.is_alive():
            self._thread.join(timeout=3)

    def _start_server(self) -> None:
        import uvicorn

        config = uvicorn.Config(
            self._asgi_app,
            host=self._host,
            port=self._port,
            log_config=None,
            access_log=False,
            log_level="warning",
        )
        self._uvicorn = uvicorn.Server(config)
        self._thread = threading.Thread(
            target=self._run_server, name="copilot-uvicorn", daemon=True
        )
        self._thread.start()

    def _run_server(self) -> None:
        try:
            self._uvicorn.run()  # type: ignore[union-attr]
        except Exception as exc:  # pragma: no cover - startup failure path
            metrics.log(f"server error: {exc}", level="error")

    # -- actions -----------------------------------------------------------
    def action_quit(self) -> None:
        self.exit()

    def action_clear_log(self) -> None:
        self.query_one("#activity", RichLog).clear()
        self._write_log(time.time(), "activity log cleared", "info")

    def action_reset_stats(self) -> None:
        metrics.reset()
        self.refresh_dashboard()
        self.refresh_table()
        self._write_log(time.time(), "metrics reset", "warn")

    def on_button_pressed(self, event: Button.Pressed) -> None:
        if event.button.id == "refresh-tokens":
            metrics.refresh_last_exchange_tokens()
            self.refresh_dashboard()
            self.refresh_exchange()
            self.refresh_table()
            self.notify("Token estimates refreshed", severity="information")
        elif event.button.id == "refresh-auth":
            if not self._auth_refreshing:
                self._auth_refreshing = True
                self.notify("Refreshing Copilot session…", timeout=3)
                threading.Thread(target=self._refresh_auth, daemon=True).start()

    def on_data_table_row_selected(self, event: DataTable.RowSelected) -> None:
        rid = str(event.row_key.value)
        self._pinned_rid = rid
        self._sent_sig = self._recv_sig = None
        self.refresh_exchange()
        self.notify(f"Inspecting {rid}", timeout=2)

    def action_live_exchange(self) -> None:
        self._pinned_rid = None
        self._sent_sig = self._recv_sig = None
        self.refresh_exchange()
        self.notify("Live exchange", timeout=2)

    def action_toggle_theme(self) -> None:
        try:
            names = list(self.available_themes)  # type: ignore[attr-defined]
        except Exception:
            names = ["textual-dark", "textual-light"]
        if not names:
            return
        current = getattr(self, "theme", "")
        idx = names.index(current) if current in names else 0
        self.theme = names[(idx + 1) % len(names)]  # type: ignore[attr-defined]
        self.notify(f"Theme: {self.theme}", timeout=2)

    def action_export_stats(self) -> None:
        snap = metrics.snapshot()
        path = os.path.join(
            os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
            "session",
            "dashboard_stats.json",
        )
        try:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w", encoding="utf-8") as fh:
                json.dump(snap, fh, indent=2, default=str)
            self.notify(f"Stats exported to {path}", timeout=4)
        except Exception as exc:
            self.notify(f"Export failed: {exc}", severity="error", timeout=5)

    def action_copy_response(self) -> None:
        s = self._last_status or metrics.snapshot()
        ex = self._current_exchange(s)
        text = (ex or {}).get("response") or ""
        if not text:
            self.notify("No response to copy", severity="warning", timeout=3)
            return
        try:
            self.copy_to_clipboard(text)  # type: ignore[attr-defined]
            self.notify("Response copied", timeout=2)
        except Exception as exc:
            self.notify(f"Copy failed: {exc}", severity="error", timeout=4)

    def action_show_help(self) -> None:
        self.push_screen(HelpScreen())

    def _current_exchange(self, s: dict) -> Optional[dict]:
        if self._pinned_rid:
            for ex in s.get("exchanges", []):
                if ex.get("id") == self._pinned_rid:
                    return ex
        return s.get("last_exchange")

    def refresh_mcp(self) -> None:
        if not self._has_ui():
            return
        path = os.path.join(
            os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
            "session",
            "mcp_conversation.txt",
        )
        try:
            with open(path, "r", encoding="utf-8") as fh:
                cid = fh.read().strip()
        except OSError:
            cid = ""
        self.query_one("#status-mcp", Static).update(
            Text(f"MCP {_short_cid(cid) if cid else 'none'}", style="dim")
        )

    def _refresh_auth(self) -> None:
        try:
            from .api import client

            client._fresh_auth(force=True)  # type: ignore[attr-defined]
            self.call_from_thread(
                self.notify, "Copilot session refreshed", severity="information"
            )
        except Exception as exc:
            self.call_from_thread(
                self.notify, f"Session refresh failed: {exc}", severity="error"
            )
        finally:
            self._auth_refreshing = False
            try:
                self.call_from_thread(self.refresh_dashboard)
            except Exception:
                pass

    # -- animation ---------------------------------------------------------
    def animate(self) -> None:
        self._pulse = (self._pulse + 1) % 2
        self._spin = (self._spin + 1) % len(SPINNER)

    # -- live updates ------------------------------------------------------
    def _write_log(self, ts: float, line: str, level: str) -> None:
        stamp = time.strftime("%H:%M:%S", time.localtime(ts))
        tag = {
            "error": "✗",
            "warn": "!",
            "success": "✓",
            "request": "»",
            "info": "·",
        }.get(level, "·")
        text = Text()
        text.append(f"{stamp} ", style="dim")
        text.append(f"{tag} ", style=LEVEL_STYLE.get(level, "dim"))
        text.append(line, style="white" if level == "info" else LEVEL_STYLE.get(level, "white"))
        self.query_one("#activity", RichLog).write(text)

    def _has_ui(self) -> bool:
        try:
            self.query_one("#hero-status", Static)
            return True
        except NoMatches:
            return False

    def refresh_dashboard(self) -> None:
        if not self._has_ui():
            return
        s = metrics.snapshot()
        self._last_status = s

        live = "●" if self._pulse else "○"
        self.query_one("#hero-status", Static).update(
            Text(f"{live} LIVE", style="bold bright_green")
        )
        self.query_one("#hero-meta", Static).update(
            f"http://{self._host}:{self._port} · {MODEL_NAME} · up {_fmt_uptime(s['uptime'])}"
        )

        self.query_one("#stat-requests", Digits).update(str(s["total"]))
        self.query_one("#stat-active", Digits).update(str(s["active"]))
        self.query_one("#stat-done", Digits).update(str(s["completed"]))
        self.query_one("#stat-errors", Digits).update(str(s["errors"]))
        avg = s["avg_latency"]
        self.query_one("#stat-latency", Static).update(
            Text(_fmt_latency(avg) if avg else "—", style=_rate_style(avg))
        )
        self.query_one("#stat-tokens", Static).update(
            f"{_fmt_tokens(s['tokens_in'])} / {_fmt_tokens(s['tokens_out'])}"
        )

        rate_width = max(20, self.query_one("#rate-spark", Static).size.width or 40)
        lat_width = max(20, self.query_one("#latency-spark", Static).size.width or 40)
        self.query_one("#rate-spark", Static).update(
            _sparkline(s["rate_buckets"], rate_width, "cyan")
        )
        self.query_one("#latency-spark", Static).update(
            _sparkline(s["latencies"], lat_width, _rate_style(avg))
        )

        rpm = sum(s["rate_buckets"])
        limit = float(RATE_LIMIT_RPM or 0)
        if limit:
            self.query_one("#perf-title", Static).update(
                f"PERFORMANCE · {rpm:g}/{limit:g} rpm"
            )
            bar = self.query_one("#rate-bar", ProgressBar)
            bar.update(total=limit, progress=min(rpm, limit))
        else:
            self.query_one("#perf-title", Static).update("PERFORMANCE · unlimited")
            self.query_one("#rate-bar", ProgressBar).update(total=1, progress=0)

        ttft = s["avg_ttft"]
        tps = s["avg_tps"]
        self.query_one("#perf-ttft", Static).update(
            f"TTFT {_fmt_latency(ttft) if ttft else '—'} · {_fmt_tps(tps)} tok/s"
        )
        self.query_one("#perf-latency", Static).update(
            f"p50 {_fmt_latency(s['p50'])} · p95 {_fmt_latency(s['p95'])} · OK {s['success_rate']:.0f}%"
        )
        status_mix = Text()
        status_mix.append(f"OK {s['completed']} ", style="green")
        status_mix.append(f"ERR {s['errors']} ", style="red")
        status_mix.append(f"RL {s['rate_limited']}", style="yellow")
        self.query_one("#perf-status", Static).update(status_mix)
        tools = sorted(s["tool_counts"].items(), key=lambda kv: (-kv[1], kv[0]))[:2]
        tool_line = " · ".join(
            f"{name.replace('copilot_', '')}×{count}" for name, count in tools
        ) or "none"
        self.query_one("#perf-tools", Static).update(f"TOOLS {tool_line}")

        if s["upstream_busy"]:
            spin = SPINNER[self._spin]
            up = Text(f"{spin} UPSTREAM BUSY {s['upstream_elapsed']:.1f}s", style="bold yellow")
        else:
            up = Text("● UPSTREAM IDLE", style="green")
        self.query_one("#status-upstream", Static).update(up)
        self.query_one("#status-queue", Static).update(
            Text(f"QUEUE {s['queue_depth']}", style="cyan" if s["queue_depth"] else "dim")
        )
        last_error = s.get("last_error")
        if last_error:
            msg = (last_error.get("message") or "error")[:28]
            self.query_one("#status-error", Static).update(
                Text(f"ERR {msg}", style="red")
            )
        else:
            self.query_one("#status-error", Static).update(
                Text("ERR none", style="dim")
            )
        auth = s.get("auth") or {}
        expires = auth.get("expires_in")
        auth_text = f"AUTH {_fmt_auth(expires)}" if expires is not None else "AUTH ?"
        self.query_one("#status-auth", Static).update(Text(auth_text, style="dim"))

        for ts, kind, data in metrics.drain_events():
            if kind == "log":
                self._write_log(ts, data.get("line", ""), data.get("level", "info"))
            elif kind == "request_end":
                if data.get("status") == "error":
                    msg = (data.get("error") or "request failed")[:100]
                    self.notify(f"Request failed: {msg}", severity="error", timeout=6)
                elif data.get("status") == "rate_limited":
                    self.notify(
                        "Rate limit hit — request rejected",
                        severity="warning",
                        timeout=4,
                    )

    def refresh_exchange(self) -> None:
        if not self._has_ui():
            return
        s = self._last_status or metrics.snapshot()
        if self._pinned_rid and not any(
            e.get("id") == self._pinned_rid for e in s.get("exchanges", [])
        ):
            self._pinned_rid = None
        ex = self._current_exchange(s)
        sent = self.query_one("#sent", RichLog)
        recv = self.query_one("#received", RichLog)
        if not ex:
            if self._sent_sig is not None:
                sent.clear()
                recv.clear()
                self.query_one("#sent-title", Static).update("SENT TO COPILOT")
                self.query_one("#received-title", Static).update("RECEIVED FROM COPILOT")
                self._sent_sig = None
                self._recv_sig = None
            return
        tag = "PINNED" if self._pinned_rid else "LIVE"
        rid = ex.get("id")
        prompt = ex.get("prompt") or ""
        prompt_display = prompt + (
            "\n… [truncated]" if ex.get("prompt_truncated") else ""
        )
        sent_sig = (rid, len(prompt), tag)
        if sent_sig != self._sent_sig:
            sent.clear()
            if prompt_display:
                sent.write(Text(prompt_display, style="white"))
            self._sent_sig = sent_sig
            self.query_one("#sent-title", Static).update(
                f"SENT · {tag} · {ex.get('model', 'copilot')} "
                f"{'stream' if ex.get('stream') else 'sync'} · "
                f"~{_fmt_tokens(ex.get('prompt_tokens', 0))} tok"
            )
        response = ex.get("response") or ""
        response_display = response + (
            "\n… [truncated]" if ex.get("response_truncated") else ""
        )
        status = ex.get("status") or "running"
        recv_sig = (rid, len(response), status, tag)
        if recv_sig != self._recv_sig:
            recv.clear()
            if response_display:
                recv.write(Text(response_display, style="white"))
            elif status == "running":
                recv.write(Text("waiting for Copilot…", style="dim"))
            elif ex.get("error"):
                recv.write(Text(ex["error"], style="red"))
            else:
                recv.write(Text("(empty response)", style="dim"))
            self._recv_sig = recv_sig
            tok = ex.get("completion_tokens") or (
                max(1, len(response) // 4) if response else 0
            )
            self.query_one("#received-title", Static).update(
                f"RECEIVED · {tag} · {status} · ~{_fmt_tokens(tok)} tok"
            )

    def refresh_table(self) -> None:
        if not self._has_ui():
            return
        s = self._last_status or metrics.snapshot()
        table = self.query_one("#requests", DataTable)
        table.clear()
        rows = list(reversed(s["requests"]))
        if not rows:
            table.add_row("—", "—", "waiting for requests…", "—", "—", "—")
            return
        for rec in rows:
            status = rec["status"]
            table.add_row(
                time.strftime("%H:%M:%S", time.localtime(rec["started"])),
                _short_cid(rec["conversation_id"]),
                (rec["prompt"] or "—")[:25],
                Text(
                    "rate-limit" if status == "rate_limited" else status,
                    style=STATUS_STYLE.get(status, "dim"),
                ),
                _fmt_latency(rec["latency"]),
                f"{_fmt_tokens(rec.get('prompt_tokens', 0))}/{_fmt_tokens(rec.get('response_tokens', 0))}",
                key=rec["id"],
            )


def run_dashboard(asgi_app, host: str, port: int) -> None:
    BridgeDashboard(asgi_app, host, port, serve=True).run()
