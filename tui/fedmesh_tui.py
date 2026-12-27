"""Terminal UI for ./fedmesh.

The TUI holds no lab logic: every button runs a ./fedmesh command and shows its
output. Status comes from `./fedmesh status --json`; the failover drill parses
the `FM probe` / `FM event` / `FM summary` lines that `./fedmesh failover`
prints.

  ./fedmesh tui            (creates tui/.venv on first run)
"""
from __future__ import annotations

import asyncio
import json
import os
import re
import signal
from pathlib import Path

from rich.text import Text
from textual import on, work
from textual.app import App, ComposeResult
from textual.binding import Binding
from textual.containers import Grid, Horizontal, Vertical
from textual.screen import ModalScreen
from textual.widgets import Button, Footer, Input, Label, RichLog, Sparkline, Static

try:
    from . import logos  # type: ignore[no-redef]
except ImportError:  # run as a script
    import logos  # type: ignore[no-redef]

ROOT = Path(__file__).resolve().parent.parent
FEDMESH = str(ROOT / "fedmesh")
LOCAL_MS = int(os.environ.get("LOCAL_MS", "40"))
SPARK_CAP_MS = 400  # cap spikes so the local (~5 ms) vs remote (~120 ms) step stays visible
PROBE = re.compile(r"^FM probe t=(\d+) phase=(\w+) code=(\d+) ms=(\d+)")
EVENT = re.compile(r"^FM event phase=(\w+)")
SUMMARY = re.compile(r"^FM summary (.*)")

ACTIONS = [
    # id, label, args, help
    ("preflight", "Preflight", ["preflight"], "tools, credentials, quotas, VPC BPA"),
    ("up", "Create clusters", ["up"], "two EKS clusters in parallel (~20 min)"),
    ("mesh", "Build mesh", ["mesh"], "CA, Istio ambient, federation, rotation"),
    ("app", "Deploy app", ["app"], "retail store, global catalog, ingress"),
    ("failover", "Failover drill", ["failover", "--seconds", "60"], "drain the primary catalog for 60 s"),
    ("down", "Tear down", ["down", "--yes"], "delete clusters, load balancers, roles"),
]


class ConfirmDown(ModalScreen[bool]):
    """Typed confirmation for the destructive teardown."""

    DEFAULT_CSS = """
    ConfirmDown { align: center middle; }
    #box { width: 72; height: auto; border: thick $error; padding: 1 2; background: $panel; }
    #box Label { margin-bottom: 1; }
    #row { height: auto; margin-top: 1; }
    """

    def compose(self) -> ComposeResult:
        with Vertical(id="box"):
            yield Label("[b red]Tear down the lab[/]")
            yield Label(
                "Deletes both EKS clusters, their VPCs, load balancers and the rotator IAM roles. "
                "Local data/ (demo CA keys) is kept."
            )
            yield Input(placeholder="Type DELETE to confirm", id="confirm")
            with Horizontal(id="row"):
                yield Button("Delete", variant="error", id="yes", disabled=True)
                yield Button("Cancel", id="no")

    @on(Input.Changed, "#confirm")
    def _typed(self, event: Input.Changed) -> None:
        self.query_one("#yes", Button).disabled = event.value != "DELETE"

    @on(Button.Pressed, "#yes")
    def _yes(self) -> None:
        self.dismiss(True)

    @on(Button.Pressed, "#no")
    def _no(self) -> None:
        self.dismiss(False)


class RegionPanel(Static):
    """Health of one cluster, rendered from one entry of `status --json`."""

    def __init__(self, title: str, **kw) -> None:
        super().__init__(**kw)
        self.border_title = title
        self.update(Text("waiting for status…", style="dim"))

    def show(self, c: dict) -> None:
        def row(ok: bool | None, label: str, value: str) -> Text:
            dot = Text("● ", style="green" if ok else ("yellow" if ok is None else "red"))
            return dot + Text(f"{label:<11}", style="bold") + Text(value)

        eks = c.get("eks") or {}
        nodes = c.get("nodes") or {}
        peer = c.get("peer") or {}
        ing = c.get("ingress") or {}
        cidrs = eks.get("cidrs") or []

        def full(v: str | None) -> bool:
            return bool(v) and v != "0/0" and v.split("/")[0] == v.split("/")[1]

        lines = [
            row(eks.get("status") == "ACTIVE", "EKS", f"{eks.get('status', 'absent')} {eks.get('version', '')}"),
            row(nodes.get("total", 0) > 0 and nodes.get("ready") == nodes.get("total"), "nodes",
                f"{nodes.get('ready', 0)}/{nodes.get('total', 0)} Ready"),
            row(bool(eks.get("private")) and "0.0.0.0/0" not in cidrs, "API",
                f"private endpoint {'on' if eks.get('private') else 'OFF'}, public {len(cidrs)} CIDR(s)"),
            Text(f"             {', '.join(cidrs) or '-'}", style="dim"),
            row(full(c.get("istiod")), "istiod", c.get("istiod") or "absent"),
            row(peer.get("status") == "synced", "peer", f"{peer.get('name', '-')} {peer.get('status', 'not federated')}"),
            row(bool(c.get("eastwest_programmed")), "east-west", "programmed" if c.get("eastwest_programmed") else "absent"),
            row(bool(c.get("rotated_at")), "rotation", c.get("rotated_at") or "never"),
            row(full(c.get("catalog")), "catalog", c.get("catalog") or "absent"),
            row(ing.get("http") == 200, "storefront",
                f"HTTP {ing.get('http')} {ing.get('ms')} ms" if ing else "pending"),
        ]
        if ing:
            lines.append(Text(f"  {ing['url']}", style="dim link " + ing["url"]))
        self.update(Text("\n").join(lines))


class FailoverPanel(Vertical):
    """Live view of the failover drill."""

    def compose(self) -> ComposeResult:
        yield Label("", id="fo-phase")
        yield Sparkline([], id="fo-spark")
        yield Label("", id="fo-stats")
        yield Label("", id="fo-table")

    def on_mount(self) -> None:
        self.border_title = "Failover drill: ui → catalog (ms per request)"
        self.reset()

    def reset(self) -> None:
        self.samples: list[int] = []
        self.counts = {"ok": 0, "fail": 0, "local": 0}
        self.by_phase: dict[str, list[tuple[int, int]]] = {}
        self.phase = "idle"
        self._paint()

    def event(self, phase: str) -> None:
        self.phase = phase
        self._paint()

    def probe(self, phase: str, code: int, ms: int) -> None:
        self.phase = phase
        self.samples = (self.samples + [min(ms, SPARK_CAP_MS)])[-160:]
        self.by_phase.setdefault(phase, []).append((code, ms))
        if code == 200:
            self.counts["ok"] += 1
            if ms < LOCAL_MS:
                self.counts["local"] += 1
        else:
            self.counts["fail"] += 1
        self._paint()

    def _paint(self) -> None:
        colors = {"baseline": "green", "drain": "red", "restore": "yellow", "done": "cyan", "idle": "dim",
                  "stopped": "yellow", "failed": "red"}
        where = {
            "baseline": "both Regions serve catalog",
            "drain": "us-east-1 catalog at 0 replicas: every call crosses to sa-east-1",
            "restore": "local catalog coming back",
            "done": "drill finished, local catalog restored",
            "stopped": "drill stopped, local catalog restored",
            "failed": "drill failed, check the output and ./fedmesh status",
            "idle": "press f to run the drill",
        }
        self.query_one("#fo-phase", Label).update(
            Text.assemble((f" {self.phase.upper()} ", f"bold reverse {colors.get(self.phase, 'white')}"), "  ",
                          where.get(self.phase, ""))
        )
        self.query_one("#fo-spark", Sparkline).data = self.samples
        n = self.counts["ok"] + self.counts["fail"]
        last = self.samples[-1] if self.samples else 0
        local_pct = 100 * self.counts["local"] // n if n else 0
        self.query_one("#fo-stats", Label).update(
            Text.assemble(
                ("requests ", "bold"), str(n), "   ", ("failed ", "bold"),
                (str(self.counts["fail"]), "red" if self.counts["fail"] else "green"), "   ",
                ("served locally ", "bold"), f"{local_pct}%", "   ", ("last ", "bold"), f"{last} ms",
            )
        )
        rows = [Text(f"{'phase':<10}{'requests':>9}{'failed':>8}{'local':>8}{'p50 ms':>9}", style="bold dim")]
        for ph in ("baseline", "drain", "restore"):
            got = self.by_phase.get(ph)
            if not got:
                continue
            ok_ms = sorted(m for c, m in got if c == 200)
            fail = sum(1 for c, _ in got if c != 200)
            loc = sum(1 for m in ok_ms if m < LOCAL_MS)
            p50 = ok_ms[len(ok_ms) // 2] if ok_ms else 0
            rows.append(Text(f"{ph:<10}{len(got):>9}{fail:>8}{100 * loc // len(got):>7}%{p50:>9}",
                             style=colors.get(ph, "")))
        self.query_one("#fo-table", Label).update(Text("\n").join(rows))


class FedmeshApp(App):
    TITLE = "fedmesh"
    CSS = """
    Screen { layout: vertical; }
    #header { height: 10; padding: 0 1; background: $boost; }
    .logo { width: auto; padding: 1 1 0 1; }
    #title { width: 1fr; content-align: center middle; height: 100%; }
    #body { height: 1fr; }
    #actions { width: 26; padding: 0 1; }
    #actions Button { width: 100%; height: 3; min-width: 10; }
    #actions .section { color: $accent; text-style: bold; margin: 1 0 0 0; }
    #actions .hint { color: $text-muted; margin-top: 1; }
    #main { width: 1fr; }
    #regions { grid-size: 2; grid-gutter: 0 1; height: 15; }
    RegionPanel { border: round $accent; padding: 0 1; height: 100%; }
    FailoverPanel { border: round $warning; height: 12; padding: 0 1; }
    #fo-spark { height: 3; margin: 0 0; }
    #fo-table { margin-top: 1; }
    #log { border: round $primary; height: 1fr; }
    """

    BINDINGS = [
        Binding("p", "run('preflight')", "Preflight"),
        Binding("u", "run('up')", "Create"),
        Binding("m", "run('mesh')", "Mesh"),
        Binding("a", "run('app')", "App"),
        Binding("f", "run('failover')", "Failover"),
        Binding("s", "refresh_status", "Status"),
        Binding("x", "cancel", "Stop command"),
        Binding("d", "run('down')", "Tear down"),
        Binding("q", "quit", "Quit"),
    ]

    def __init__(self) -> None:
        super().__init__()
        self.proc: asyncio.subprocess.Process | None = None

    # --- layout -----------------------------------------------------------------
    def compose(self) -> ComposeResult:
        with Horizontal(id="header"):
            yield Static(Text.from_markup(logos.EKS), classes="logo")
            yield Static(
                Text.from_markup(
                    "[b]Cross-Region failover with a federated Istio ambient mesh on Amazon EKS[/]\n\n"
                    "[dim]us-east-1 ⇄ sa-east-1 · Istio 1.31 ambient multi-primary · HBONE east-west · "
                    "12 h rotated remote secrets[/]",
                    justify="center",
                ),
                id="title",
            )
            yield Static(Text.from_markup(logos.ISTIO), classes="logo")
        with Horizontal(id="body"):
            with Vertical(id="actions"):
                yield Label("BUILD", classes="section")
                for n, (aid, label, _args, hint) in enumerate(ACTIONS, 1):
                    if aid == "failover":
                        yield Label("OPERATE", classes="section")
                        yield Button("Refresh status", id="btn-status", variant="primary", tooltip="./fedmesh status")
                    if aid == "down":
                        yield Label("CLEAN UP", classes="section")
                    text = f"{n}  {label}" if n <= 4 else label
                    btn = Button(text, id=f"btn-{aid}", variant="error" if aid == "down" else
                                 ("warning" if aid == "failover" else "default"), tooltip=hint)
                    yield btn
                yield Label("Hover for details.\nKiali: ./fedmesh kiali", classes="hint")
            with Vertical(id="main"):
                with Grid(id="regions"):
                    yield RegionPanel("us-east-1", id="region-A")
                    yield RegionPanel("sa-east-1", id="region-B")
                yield FailoverPanel()
                yield RichLog(id="log", markup=False, highlight=False, wrap=True)
        yield Footer()

    def on_mount(self) -> None:
        self.query_one("#log", RichLog).border_title = "output"
        self.action_refresh_status()
        self.set_interval(60, self._auto_refresh)

    # --- actions -------------------------------------------------------------------
    @on(Button.Pressed)
    def _button(self, event: Button.Pressed) -> None:
        bid = event.button.id or ""
        if bid == "btn-status":
            self.action_refresh_status()
        elif bid.startswith("btn-"):
            self.action_run(bid[4:])

    def action_run(self, aid: str) -> None:
        if self.proc is not None:
            self.notify("A command is already running (x stops it).", severity="warning")
            return
        args = next(a for i, _l, a, _h in ACTIONS if i == aid)
        if aid == "down":
            self.push_screen(ConfirmDown(), lambda ok: ok and self._start(args))
            return
        if aid == "failover":
            self.query_one(FailoverPanel).reset()
        self._start(args)

    def _start(self, args: list[str]) -> None:
        self.run_command(args)

    def action_cancel(self) -> None:
        if self.proc is not None and self.proc.returncode is None:
            # SIGINT lets `fedmesh failover` restore the catalog before it exits.
            os.killpg(self.proc.pid, signal.SIGINT)
            self.notify("Stopping…")

    def _auto_refresh(self) -> None:
        if self.proc is None:
            self.action_refresh_status()

    # --- workers ----------------------------------------------------------------------
    @work(exclusive=True, group="cmd")
    async def run_command(self, args: list[str]) -> None:
        log = self.query_one("#log", RichLog)
        panel = self.query_one(FailoverPanel)
        log.write(Text(f"$ ./fedmesh {' '.join(args)}", style="bold cyan"))
        env = {**os.environ, "FEDMESH_COLOR": "1"}
        self.proc = await asyncio.create_subprocess_exec(
            FEDMESH, *args, cwd=ROOT, env=env, stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT, start_new_session=True,
        )
        assert self.proc.stdout
        async for raw in self.proc.stdout:
            line = raw.decode(errors="replace").rstrip("\n")
            if m := PROBE.match(line):
                panel.probe(m[2], int(m[3]), int(m[4]))
                continue
            if m := EVENT.match(line):
                panel.event(m[1])
                continue
            if m := SUMMARY.match(line):
                log.write(Text(f"summary  {m[1]}", style="bold"))
                continue
            log.write(Text.from_ansi(line))
        rc = await self.proc.wait()
        self.proc = None
        stopped = rc in (130, -signal.SIGINT)
        if args[0] == "failover" and panel.phase not in ("done", "idle"):
            panel.event("stopped" if stopped else "failed")
        if stopped:
            log.write(Text("stopped", style="yellow"))
            self.notify(f"./fedmesh {args[0]} stopped", severity="warning")
        else:
            log.write(Text(f"exit {rc}", style="green" if rc == 0 else "bold red"))
            self.notify(f"./fedmesh {args[0]} finished" if rc == 0 else f"./fedmesh {args[0]} failed (exit {rc})",
                        severity="information" if rc == 0 else "error")
        self.action_refresh_status()

    @work(exclusive=True, group="status")
    async def action_refresh_status(self) -> None:
        self.sub_title = "refreshing status…"
        proc = await asyncio.create_subprocess_exec(
            FEDMESH, "status", "--json", cwd=ROOT,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        )
        out, err = await proc.communicate()
        try:
            data = json.loads(out)
        except json.JSONDecodeError:
            self.sub_title = "status unavailable"
            self.query_one("#log", RichLog).write(Text(err.decode(errors="replace").strip() or "status failed", style="red"))
            return
        for c in data.get("clusters", []):
            self.query_one(f"#region-{c['side']}", RegionPanel).show(c)
        self.sub_title = f"status {data.get('generated_at', '')}"


def main() -> None:
    FedmeshApp().run()


if __name__ == "__main__":
    main()
