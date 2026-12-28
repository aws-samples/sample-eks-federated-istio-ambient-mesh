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
    from . import art, icons  # type: ignore[no-redef]
except ImportError:  # run as a script
    import art  # type: ignore[no-redef]
    import icons  # type: ignore[no-redef]

ROOT = Path(__file__).resolve().parent.parent
FEDMESH = str(ROOT / "fedmesh")
LOCAL_MS = int(os.environ.get("LOCAL_MS", "40"))
SPARK_CAP_MS = 400  # cap spikes so the local (~5 ms) vs remote (~120 ms) step stays visible
PROBE = re.compile(r"^FM probe t=(\d+) phase=(\w+) code=(\d+) ms=(\d+)")
EVENT = re.compile(r"^FM event phase=(\w+)")
SUMMARY = re.compile(r"^FM summary (.*)")
# FEDMESH_MASK=1 (screenshots): hide load balancer hostnames and IPv4 addresses.
MASK = os.environ.get("FEDMESH_MASK") == "1"
_ELB = re.compile(r"[a-z0-9]{20,}-\d+\.([a-z]{2}-[a-z]+-\d)\.elb\.amazonaws\.com")
_IP = re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}\b")
_DOC_IPS = iter(f"198.51.100.{n}" for n in range(1, 255))


def mask(text: str) -> str:
    if not MASK:
        return text
    text = _ELB.sub(lambda m: f"k8s-demo-ingress-0123456789.{m[1]}.elb.amazonaws.com", text)
    seen: dict[str, str] = {}
    return _IP.sub(lambda m: seen.setdefault(m[0], next(_DOC_IPS)), text)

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


def _gradient(lines: list[str], top: str, bottom: str) -> Text:
    """Colour block letters with a vertical gradient (top -> bottom)."""
    t0 = [int(top[i:i + 2], 16) for i in (1, 3, 5)]
    t1 = [int(bottom[i:i + 2], 16) for i in (1, 3, 5)]
    out = Text()
    for n, line in enumerate(lines):
        f = n / max(1, len(lines) - 1)
        c = "#" + "".join(f"{round(a + (b - a) * f):02x}" for a, b in zip(t0, t1))
        out.append(line, style=f"bold {c}")
        if n < len(lines) - 1:
            out.append("\n")
    return out


# Brand colours: AWS orange, Istio blue, Kiali cyan.
WORDMARK_STYLE = {"EKS": ("#FFB347", "#ED7100"), "ISTIO": ("#8FA9E0", "#466BB0"), "KIALI": ("#9FE3FF", "#0093DD")}


class Wordmark(Static):
    def __init__(self, word: str) -> None:
        super().__init__(_gradient(art.WORDMARKS[word], *WORDMARK_STYLE[word]), classes="wordmark")


class LogoBanner(Horizontal):
    """Official EKS, Istio and Kiali logos next to their ANSI Shadow wordmarks."""

    def compose(self) -> ComposeResult:
        for name, word in (("eks", "EKS"), ("istio", "ISTIO"), ("kiali", "KIALI")):
            yield icons.logo(name, classes="hlogo")
            yield Wordmark(word)


class Banner(Static):
    """EKS × ISTIO + KIALI in ANSI Shadow letters, like the EKS Workshop banner."""

    def on_mount(self) -> None:
        sep = ["   ", "   ", " × ", "   ", "   ", "   "]
        plus = ["   ", "   ", " + ", "   ", "   ", "   "]
        parts = [_gradient(art.WORDMARKS["EKS"], *WORDMARK_STYLE["EKS"]),
                 Text("\n".join(sep), style="bold #888888"),
                 _gradient(art.WORDMARKS["ISTIO"], *WORDMARK_STYLE["ISTIO"]),
                 Text("\n".join(plus), style="bold #888888"),
                 _gradient(art.WORDMARKS["KIALI"], *WORDMARK_STYLE["KIALI"])]
        rows = [p.split("\n") for p in parts]
        out = Text()
        for i in range(6):
            for r in rows:
                out.append_text(r[i] if i < len(r) else Text(""))
            if i < 5:
                out.append("\n")
        self.update(out)


# Stack tiles: id, badge, brand colour, name.
# Stack tiles: id, badge, brand colour, name, logo (tui/assets/<logo>.png).
TILES = [
    ("eks", "EKS", "#ED7100", "Amazon EKS", "eks"),
    ("istiod", "IST", "#466BB0", "Istio istiod", "istio"),
    ("ztunnel", "ZT", "#466BB0", "ztunnel L4 mTLS", "istio"),
    ("waypoint", "ENV", "#AC6199", "Waypoint L7", "envoy"),
    ("eastwest", "E-W", "#466BB0", "East-west gateway", "istio"),
    ("gwapi", "GW", "#326CE5", "Gateway API", "kubernetes"),
    ("kiali", "KIA", "#0093DD", "Kiali", "kiali"),
    ("prometheus", "PRM", "#E6522C", "Prometheus", "prometheus"),
    ("app", "APP", "#326CE5", "Retail store app", "kubernetes"),
    ("ingress", "ELB", "#8C4FFF", "Ingress LB", "elb"),
    ("rotator", "IAM", "#DD344C", "Token rotator", "iam"),
    ("logs", "CW", "#E7157B", "Control plane logs", "cloudwatch"),
]


def _tag(images: list[str] | None, needle: str) -> str:
    for img in images or []:
        if needle in img:
            return img.rsplit(":", 1)[-1].removesuffix("-distroless")
    return ""


def _ready(w: dict | None) -> bool | None:
    if not w:
        return None
    return w.get("desired", 0) > 0 and w.get("ready", 0) >= w.get("desired", 0)


def tile_state(tid: str, c: dict) -> tuple[bool | None, str]:
    """(healthy?, short detail) of one stack component in one cluster."""
    st, eks, ing = c.get("stack") or {}, c.get("eks") or {}, c.get("ingress") or {}
    nodes = c.get("nodes") or {}
    if tid == "eks":
        ok = eks.get("status") == "ACTIVE" and nodes.get("total", 0) > 0 and nodes.get("ready") == nodes.get("total")
        return ok, f"{eks.get('version', '-')} · {nodes.get('ready', 0)}/{nodes.get('total', 0)} nodes"
    if tid == "istiod":
        return _ready(st.get("istiod")), f"{st.get('istio_version') or '-'} ambient"
    if tid == "ztunnel":
        z = st.get("ztunnel") or {}
        return _ready(z), f"{z.get('ready', 0)}/{z.get('desired', 0)} nodes"
    if tid == "waypoint":
        return _ready(st.get("waypoint")), "Envoy demo-waypoint"
    if tid == "eastwest":
        peer = (c.get("peer") or {}).get("status")
        return bool(c.get("eastwest_programmed")) and peer == "synced", f"HBONE {peer or '-'}"
    if tid == "gwapi":
        g = st.get("gateway_api")
        return (g is not None and g.get("channel") == "experimental"), (f"{g['version']} {g['channel']}" if g else "absent")
    if tid == "kiali":
        k = st.get("kiali")
        return _ready(k), _tag((k or {}).get("images"), "kiali") or "absent"
    if tid == "prometheus":
        p = st.get("prometheus")
        return _ready(p), _tag((p or {}).get("images"), "prom/prometheus") or "absent"
    if tid == "app":
        a = st.get("app") or {}
        return a.get("total", 0) > 0 and a.get("ready") == a.get("total"), f"{a.get('ready', 0)}/{a.get('total', 0)} workloads"
    if tid == "ingress":
        return (ing.get("http") == 200) if ing else None, (f"HTTP {ing.get('http')} · {ing.get('ms')} ms" if ing else "pending")
    if tid == "rotator":
        r = c.get("rotated_at")
        return bool(r), (f"12 h · {r[11:16]}Z" if r else "never rotated")
    if tid == "logs":
        logs = eks.get("logs") or []
        return {"audit", "authenticator"} <= set(logs), ", ".join(l.replace("authenticator", "authn") for l in logs) or "off"
    return None, ""


class StackTile(Horizontal):
    """Logo (or a brand-coloured badge) plus name, detail and one dot per cluster."""

    def __init__(self, tid: str, badge: str, color: str, name: str, logo: str) -> None:
        super().__init__(id=f"tile-{tid}", classes="tile")
        self.tid, self.badge, self.color, self.label_text, self.logo = tid, badge, color, name, logo
        self.body = Static(classes="tile-body")

    def compose(self) -> ComposeResult:
        img = icons.logo(self.logo, classes="tile-logo")
        yield img if img is not None else Static(self._badge(), classes="tile-badge")
        yield self.body

    def on_mount(self) -> None:
        self.paint([])

    def _badge(self) -> Text:
        b = f"bold #ffffff on {self.color}"
        return Text.assemble((" " * 5, b), "\n", (f"{self.badge:^5}", b), "\n", (" " * 5, b))

    def paint(self, clusters: list[dict]) -> None:
        states = [(c.get("context", "?"), *tile_state(self.tid, c)) for c in clusters]
        detail = states[0][2] if states else "…"
        dots = Text()
        for ctx, ok, _d in states:
            dots.append("● ", style="green" if ok else ("grey50" if ok is None else "red"))
            dots.append(f"{ctx}  ", style="dim")
        if not states:
            dots.append("waiting for status", style="dim")
        out = Text.assemble((self.label_text, "bold"), "\n", (detail, "grey70"), "\n", dots)
        out.no_wrap, out.overflow = True, "ellipsis"
        self.body.update(out)


class StackPanel(Grid):
    """Every component of the running stack, with health per cluster."""

    def compose(self) -> ComposeResult:
        for t in TILES:
            yield StackTile(*t)

    def on_mount(self) -> None:
        self.border_title = "Stack"

    def show(self, clusters: list[dict]) -> None:
        for tile in self.query(StackTile):
            tile.paint(clusters)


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
    #header { height: 8; padding: 1 2 0 2; background: $boost; }
    Banner { width: auto; }
    #title { width: 1fr; content-align: center middle; height: 100%; padding: 0 2; }
    StackPanel { grid-size: 3; grid-gutter: 1 2; grid-rows: 3; height: auto; border: round $accent;
                 padding: 0 1; }
    .tile { height: 3; }
    .tile-badge, .tile-logo { width: 6; height: 3; margin-right: 2; }
    .tile-body { width: 1fr; height: 3; text-wrap: nowrap; text-overflow: ellipsis; }
    .hlogo { width: 12; height: 6; margin-right: 1; }
    .wordmark { width: auto; margin-right: 3; }
    LogoBanner { width: auto; height: 6; }
    #side { width: 60; }
    #body { height: 1fr; }
    #actions { width: 26; padding: 0 1; }
    #actions Button { width: 100%; height: 3; min-width: 10; }
    #actions .section { color: $accent; text-style: bold; margin: 1 0 0 0; }
    #actions .hint { color: $text-muted; margin-top: 1; }
    #main { width: 1fr; }
    RegionPanel { border: round $accent; padding: 0 1; height: auto; }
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
        self.clusters: list[dict] | None = None  # last `status --json`, None until loaded

    # --- layout -----------------------------------------------------------------
    def compose(self) -> ComposeResult:
        with Horizontal(id="header"):
            yield LogoBanner() if icons.GRAPHICS else Banner()
            yield Static(
                Text.from_markup(
                    "[b]Cross-Region failover[/]\n[b]federated Istio ambient[/]\n\n"
                    "[#FFB347]us-east-1[/] <-> [#8FA9E0]sa-east-1[/]\n"
                    "[dim]HBONE east-west · 12 h tokens[/]",
                    justify="center",
                ),
                id="title",
            )
        with Horizontal(id="body"):
            with Vertical(id="actions"):
                yield Label("BUILD", classes="section")
                for n, (aid, label, _args, hint) in enumerate(ACTIONS, 1):
                    if aid == "failover":
                        yield Label("OPERATE", classes="section")
                        yield Button("Refresh status", id="btn-status", variant="primary", tooltip="./fedmesh status")
                    if aid == "down":
                        yield Label("CLEAN UP", classes="section")
                    btn = Button(self._label(aid), id=f"btn-{aid}", variant="error" if aid == "down" else
                                 ("warning" if aid == "failover" else "default"), tooltip=hint)
                    yield btn
                yield Label("Hover for details.\nKiali: ./fedmesh kiali", classes="hint")
            with Vertical(id="main"):
                yield StackPanel()
                yield FailoverPanel()
                yield RichLog(id="log", markup=False, highlight=False, wrap=True)
            with Vertical(id="side"):
                yield RegionPanel("us-east-1", id="region-A")
                yield RegionPanel("sa-east-1", id="region-B")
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

    # --- lab state: which steps are done or not possible yet ----------------------------
    def _label(self, aid: str, done: bool = False) -> str:
        n, label = next((n, lbl) for n, (i, lbl, _a, _h) in enumerate(ACTIONS, 1) if i == aid)
        mark = "✓" if done else str(n)
        return f"{mark}  {label}" if n <= 4 else label

    def _state(self) -> dict[str, bool]:
        cs = self.clusters or []
        def every(fn) -> bool:
            return len(cs) == 2 and all(fn(c) for c in cs)
        def ready(c: dict, key: str) -> bool:
            return bool(_ready((c.get("stack") or {}).get(key)))
        clusters = every(lambda c: (c.get("eks") or {}).get("status") == "ACTIVE")
        mesh = clusters and every(lambda c: ready(c, "istiod") and ready(c, "ztunnel")
                                  and (c.get("peer") or {}).get("status") == "synced" and c.get("eastwest_programmed"))
        app = mesh and every(lambda c: tile_state("app", c)[0])
        exists = any((c.get("eks") or {}).get("status") for c in cs)
        return {"clusters": clusters, "mesh": mesh, "app": app, "exists": exists}

    def _blocked(self, aid: str) -> str | None:
        """Why a step can't run now (None = it can)."""
        if self.proc is not None:
            return "a command is already running (x stops it)"
        if aid == "preflight":
            return None
        if self.clusters is None:
            return "waiting for status"
        st = self._state()
        return {
            "up": "both clusters are already ACTIVE" if st["clusters"] else None,
            "mesh": ("the mesh is already built" if st["mesh"] else
                     None if st["clusters"] else "create the clusters first"),
            "app": ("the app is already deployed" if st["app"] else
                    None if st["mesh"] else "build the mesh first"),
            "failover": None if st["app"] else "deploy the app first",
            "down": None if st["exists"] else "no cluster to delete",
        }.get(aid)

    def _sync_buttons(self) -> None:
        st = self._state() if self.clusters is not None else {}
        done = {"up": st.get("clusters"), "mesh": st.get("mesh"), "app": st.get("app")}
        for aid, _l, args, hint in ACTIONS:
            btn = self.query_one(f"#btn-{aid}", Button)
            why = self._blocked(aid)
            btn.disabled = why is not None
            btn.label = self._label(aid, bool(done.get(aid)))
            btn.tooltip = f"{hint}\n({why}; run ./fedmesh {args[0]} in a shell to force)" if why else hint
        self.query_one("#btn-status", Button).disabled = self.proc is not None

    def action_run(self, aid: str) -> None:
        if why := self._blocked(aid):
            self.notify(f"Skipped: {why}.", severity="warning")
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
        self._sync_buttons()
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
            log.write(Text.from_ansi(mask(line)))
        rc = await self.proc.wait()
        self.proc = None
        self._sync_buttons()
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
            data = json.loads(mask(out.decode(errors="replace")))
        except json.JSONDecodeError:
            self.sub_title = "status unavailable"
            self.query_one("#log", RichLog).write(Text(err.decode(errors="replace").strip() or "status failed", style="red"))
            return
        for c in data.get("clusters", []):
            self.query_one(f"#region-{c['side']}", RegionPanel).show(c)
        self.query_one(StackPanel).show(data.get("clusters", []))
        self.clusters = data.get("clusters", [])
        self._sync_buttons()
        self.sub_title = f"status {data.get('generated_at', '')}"


def main() -> None:
    FedmeshApp().run()


if __name__ == "__main__":
    main()
