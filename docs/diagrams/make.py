#!/usr/bin/env python3
"""Draws the documentation diagrams as SVG, in a light and a dark version.

The style follows Sodium (design.how/systems/sodium): white and warm near-black grounds, 1px
rules, square corners, mono capitals for interface words, Inter Display for sentences, dashed
connectors, and one yellow slab for the part to look at first.

Usage:
    python3 docs/diagrams/make.py --mono CommitMono-Regular.otf --sans InterDisplay-Regular.ttf

Both fonts are SIL Open Font License; the script embeds a subset of each (only the characters
used) so the diagrams look the same everywhere. Needs fonttools and brotli
(`pip install fonttools brotli`).
"""

from __future__ import annotations

import argparse
import base64
import io
from dataclasses import dataclass, field
from pathlib import Path
from xml.sax.saxutils import escape

OUT = Path(__file__).resolve().parent

THEMES = {
    "light": dict(page="#ffffff", panel="#fafaf7", line="#e2dfd5", faint="#efede6", text1="#161512",
                  text2="#55524a", text3="#6b675e", mark="#8a8478", slab="#ffd400", slab_text="#161512",
                  slab_edge="#d9b400", wash="#fff4bf", wash_edge="#c9a700", ok="#1f7a3d"),
    "dark": dict(page="#141412", panel="#1c1b19", line="#2c2a25", faint="#22211e", text1="#f5f3ee",
                 text2="#c4c0b6", text3="#a19c90", mark="#736d61", slab="#3a3107", slab_text="#ffd400",
                 slab_edge="#ffd400", wash="#3a3107", wash_edge="#ffd400", ok="#5cc185"),
}

MONO, SANS = "pc-mono", "pc-sans"
HEAD = 38          # the frame's header row
INSET = 12         # text inset inside a box
LABEL = 11.5       # mono capitals
BODY = 13          # sans sentences
BODY_LINE = 18
CODE = 12          # mono as written


class Metrics:
    """Advance widths of the sans face, so sentences wrap where the browser will wrap them."""
    widths: dict[str, int] = {}
    units = 1000

    @classmethod
    def load(cls, path: Path) -> None:
        from fontTools.ttLib import TTFont
        font = TTFont(str(path))
        cmap, hmtx = font.getBestCmap(), font["hmtx"]
        cls.units = font["head"].unitsPerEm
        cls.widths = {chr(c): hmtx[g][0] for c, g in cmap.items() if c < 0x3000}


def sans_width(text: str, size: float = BODY) -> float:
    return sum(Metrics.widths.get(c, Metrics.units // 2) for c in text) * size / Metrics.units


def wrap(text: str, width: float, size: float = BODY) -> list[str]:
    lines, line = [], ""
    for word in text.split():
        trial = f"{line} {word}".strip()
        if line and sans_width(trial, size) > width:
            lines.append(line)
            line = word
        else:
            line = trial
    return lines + ([line] if line else [])


@dataclass
class Diagram:
    """A frame with a header row and a body of boxes, rules and dashed connectors."""
    name: str
    title: str
    meta: str
    width: int
    height: int
    items: list = field(default_factory=list)
    chars: set = field(default_factory=set)

    # Each item is a function of the theme, so one layout draws both versions.
    def add(self, draw, *texts: str) -> None:
        self.items.append(draw)
        for t in texts:
            self.chars.update(t)

    def label(self, x, y, text, color="text1", size=LABEL, caps=True, anchor="start"):
        shown = text.upper() if caps else text
        tracking = 0.66 if caps else 0
        self.add(lambda t: f'<text x="{x}" y="{y}" font-family="{MONO}" font-size="{size}" letter-spacing="{tracking}" '
                           f'fill="{t[color]}" text-anchor="{anchor}">{escape(shown)}</text>', shown)

    def sentence(self, x, y, text, width, color="text2", size=BODY) -> int:
        lines = wrap(text, width, size)
        for i, line in enumerate(lines):
            self.add(lambda t, i=i, line=line: f'<text x="{x}" y="{y + i * BODY_LINE}" font-family="{SANS}" font-size="{size}" '
                                               f'fill="{t[color]}">{escape(line)}</text>', line)
        return len(lines)

    def rule(self, x1, y1, x2, y2, color="line"):
        self.add(lambda t: f'<line x1="{x1}" y1="{y1}" x2="{x2}" y2="{y2}" stroke="{t[color]}" stroke-width="1"/>')

    def box(self, x, y, w, h, name, text="", slab=False, caps=True, fill="page", edge="line"):
        """A part of the system: its name in mono (capitals for concepts, as written for code
        names) and one or two sentences. `slab` is the one yellow part of a diagram."""
        f, e = ("slab", "slab_edge") if slab else (fill, edge)
        self.add(lambda t: f'<rect x="{x + .5}" y="{y + .5}" width="{w - 1}" height="{h - 1}" fill="{t[f]}" stroke="{t[e]}" stroke-width="1"/>')
        self.label(x + INSET, y + 22, name, color="slab_text" if slab else "text1", caps=caps)
        if text:
            self.sentence(x + INSET, y + 44, text, w - 2 * INSET, color="slab_text" if slab else "text2")

    def connect(self, points, note=None, note_at=None, note_anchor="start", end=True):
        """A dashed connector through `points`, ending in a small square at the last one (none
        where it only joins another connector)."""
        d = " ".join(("M" if i == 0 else "L") + f"{x},{y}" for i, (x, y) in enumerate(points))
        (x2, y2), (x1, y1) = points[-1], points[-2]
        # Stop the dash just short of the target and put the square there.
        dx, dy = (x2 > x1) - (x2 < x1), (y2 > y1) - (y2 < y1)
        sx, sy = x2 - dx * 2, y2 - dy * 2
        square = lambda t: f'<rect x="{sx - 2}" y="{sy - 2}" width="4" height="4" fill="{t["mark"]}"/>' if end else ""
        self.add(lambda t: f'<path d="{d}" fill="none" stroke="{t["mark"]}" stroke-width="1" stroke-dasharray="4 3"/>' + square(t))
        if note:
            nx, ny = note_at
            self.label(nx, ny, note, color="text3", size=11, caps=False, anchor=note_anchor)

    def column(self, x, y, text):
        self.label(x, y, text, color="text3", size=11)

    def svg(self, theme: dict, fonts: str) -> str:
        t = theme
        head = (f'<rect x=".5" y=".5" width="{self.width - 1}" height="{self.height - 1}" fill="{t["page"]}" stroke="{t["line"]}"/>'
                f'<rect x="1" y="1" width="{self.width - 2}" height="{HEAD - 1}" fill="{t["panel"]}"/>'
                f'<line x1="0" y1="{HEAD + .5}" x2="{self.width}" y2="{HEAD + .5}" stroke="{t["line"]}"/>'
                f'<text x="{INSET}" y="24" font-family="{MONO}" font-size="13" fill="{t["text1"]}">{escape(self.title)}</text>'
                f'<text x="{self.width - INSET}" y="24" font-family="{MONO}" font-size="{CODE}" fill="{t["text2"]}" text-anchor="end">{escape(self.meta)}</text>')
        body = "".join(item(t) for item in self.items)
        return (f'<svg xmlns="http://www.w3.org/2000/svg" width="{self.width}" height="{self.height}" '
                f'viewBox="0 0 {self.width} {self.height}" role="img" aria-label="{escape(self.title)}: {escape(self.meta)}">'
                f'<style>{fonts}</style>{head}{body}</svg>\n')


# ---------------------------------------------------------------------------------------------
# The diagrams


def overview() -> Diagram:
    d = Diagram("overview", "parachute", "one session, end to end", 960, 466)
    d.chars.update("parachute one session, end to end")
    cols = (24, 348, 672)
    for x, name in zip(cols, ("Perceive", "Decide", "Act")):
        d.column(x, 66, name)
    w = 264
    d.box(24, 84, w, 84, "Change map", "Only what moved on screen, at 10 to 30 frames a second.")
    d.box(24, 186, w, 84, "Screen graph", "The accessibility tree, plus text read from the pixels where it has gaps.")
    d.box(24, 288, w, 84, "Checks", "On-device d1: a dialog, a loading page, an error, did the step work.")
    d.box(348, 84, w, 66, "Voice", "Speech to text, on device.")
    d.box(348, 186, w, 84, "Run loop", "Runs each step the moment the model writes it, and checks it.", slab=True)
    d.box(348, 324, w, 66, "Model", "Your provider. Text in, steps out.")
    d.box(672, 84, w, 66, "HUD", "The current action, answers, stop.")
    d.box(672, 186, w, 84, "Executor", "Clicks, keys, values and drags, through the UI.")
    d.box(672, 324, w, 66, "Your apps", "Any app, on any display.")
    # Perception into the run loop: a bus on the left.
    d.connect([(288, 126), (318, 126), (318, 228)], end=False)
    d.connect([(288, 330), (318, 330), (318, 228)], end=False)
    d.connect([(288, 228), (348, 228)])
    d.connect([(480, 150), (480, 186)], "words", (488, 172))
    d.connect([(450, 270), (450, 324)], "graph, changes", (442, 302), "end")
    d.connect([(510, 324), (510, 270)], "steps", (518, 302))
    d.connect([(612, 228), (672, 228)], "steps", (620, 246))
    d.connect([(612, 200), (642, 200), (642, 117), (672, 117)])
    d.connect([(804, 270), (804, 324)], "events", (812, 302))
    d.connect([(804, 390), (804, 440), (156, 440), (156, 372)], "the screen and the tree change", (480, 432), "middle")
    return d


def turn() -> Diagram:
    """One turn as a run of steps, like an agent's tool-call log."""
    d = Diagram("turn", "one turn", "about 1 to 2 s", 960, 0)
    d.chars.update("one turn about 1 to 2 s")
    rows = [
        ("Perceive", "graph changes, changed regions, d1 flags", "40 ms", "Done"),
        ("Ask the model", "streamed: each tool call arrives on its own", "~1 s", "Done"),
        ("Check the target", "still on screen, still enabled", "1 ms", "Done"),
        ("Act", "click, type, set a value, through the UI", "20-100 ms", "Running"),
        ("Settle", "until the screen and the tree are still", "70-300 ms", "Queued"),
        ("Verify", "expect met? a dialog? an error?", "0.4 s", "Queued"),
    ]
    x0, y, w, h, gap = 60, 76, 876, 36, 22
    for i, (name, detail, time, state) in enumerate(rows):
        indent = 28 if 2 <= i <= 5 else 0
        x = x0 + indent
        running = state == "Running"
        if running:
            # The running step's tab, naming the action, as in an agent log.
            d.add(lambda t, x=x, y=y: f'<rect x="{x + .5}" y="{y - 15.5}" width="76" height="16" fill="{t["wash"]}" stroke="{t["wash_edge"]}"/>')
            d.label(x + 8, y - 4, "click a12", size=10.5, color="text1", caps=False)
        d.add(lambda t, x=x, y=y, running=running, indent=indent: f'<rect x="{x + .5}" y="{y + .5}" width="{w - indent - 1}" height="{h - 1}" fill="{t["page"]}" stroke="{t["wash_edge" if running else "line"]}"/>')
        d.label(x + INSET, y + 23, f"[{name}]", color="text1" if state != "Queued" else "text2")
        d.label(x + 230, y + 23, detail, color="text2", size=CODE, caps=False)
        d.label(x0 + w - 112, y + 23, time, color="text3", size=CODE, caps=False, anchor="end")
        word_color = "ok" if state == "Done" else ("text1" if running else "text3")
        d.label(x0 + w - INSET, y + 23, state, color=word_color, anchor="end")
        # The dashed spine and the connector into each row.
        if i < len(rows) - 1:
            sx = x - 14
            nx = x0 + (28 if 2 <= i + 1 <= 5 else 0) - 14
            d.add(lambda t, sx=sx, y=y, nx=nx: f'<path d="M{sx},{y + 18} L{sx},{y + h + gap + 18}{"" if nx == sx else f" M{sx},{y + h + gap + 18} L{nx},{y + h + gap + 18}"}" fill="none" stroke="{t["mark"]}" stroke-dasharray="4 3"/>')
        d.add(lambda t, x=x, y=y: f'<path d="M{x - 14},{y + 18} L{x},{y + 18}" stroke="{t["mark"]}" stroke-dasharray="4 3"/>')
        y += h + gap
    d.rule(24, y - 4, 936, y - 4, "faint")
    lines = d.sentence(24, y + 22, "The model writes steps as tool calls; each runs as soon as it is complete, while the model is still writing the next. Check, act, settle and verify repeat for every step. A failed check, a new dialog or an unmet expect stops the batch, and the next turn starts from what changed.", 912)
    d.height = y + 22 + (lines - 1) * BODY_LINE + 24
    return d


def screen_graph() -> Diagram:
    d = Diagram("screen-graph", "screen graph", "from pixels and the accessibility tree to steps", 960, 500)
    d.chars.update("screen graph from pixels and the accessibility tree to steps")
    for x, name in ((24, "Sources"), (312, "Graph"), (600, "What the model sees")):
        d.column(x, 66, name)
    w = 252
    d.box(24, 84, w, 84, "Accessibility tree", "a ids. Roles, labels, values and frames of the focused window.")
    d.box(24, 186, w, 84, "Screen text", "v ids. Read with Vision only where the tree has gaps.")
    d.box(24, 288, w, 84, "Locate", "v ids. d1 finds an icon or a spot on request.")
    d.box(24, 390, w, 66, "Other windows", "One line: what else is open.")
    d.box(312, 186, w, 102, "Screen graph", "One id space, fresh within about 150 ms of the screen settling. Nodes expire when their region changes.")
    d.box(312, 342, w, 84, "Executor", "Looks each id up again just before acting; a gone target stops the batch.")
    d.box(600, 84, 336, 66, "Task plan", "The user's words, checklist targets, the last expect.")
    d.box(600, 186, 336, 102, "Frontier", "In a big window, the parts the step needs in full and the rest folded into a count. Changes the graph explains go as text, not images.", slab=True)
    d.box(600, 342, 336, 84, "Model", "Answers with steps on a and v ids.")
    d.connect([(276, 126), (294, 126), (294, 228)], end=False)
    d.connect([(276, 330), (294, 330), (294, 228)], end=False)
    d.connect([(276, 423), (294, 423), (294, 330)], end=False)
    d.connect([(276, 228), (312, 228)])
    d.connect([(564, 237), (600, 237)])
    d.connect([(768, 150), (768, 186)])
    d.connect([(768, 288), (768, 342)], "text, some images", (776, 320))
    d.connect([(600, 384), (564, 384)])
    d.connect([(438, 342), (438, 288)], "events", (446, 320))
    return d


def modules() -> Diagram:
    d = Diagram("modules", "modules", "one app, five packages, one local service", 960, 470)
    d.chars.update("modules one app, five packages, one local service")
    d.box(24, 64, 912, 120, "Parachute.app", "", caps=False, fill="panel")
    parts = [("App", "menu bar, settings, onboarding, session host"), ("Engine", "run loop, task state, tracing"),
             ("Sensors", "capture, accessibility, screen text"), ("Actuators", "pointer, keys, values"),
             ("Overlay", "the HUD")]
    cw = 912 / len(parts)
    for i, (name, text) in enumerate(parts):
        x = 24 + i * cw
        if i:
            d.add(lambda t, x=x: f'<line x1="{x + .5}" y1="96" x2="{x + .5}" y2="183" stroke="{t["line"]}"/>')
        d.label(x + INSET, 120, name, size=CODE, caps=False)
        d.sentence(x + INSET, 142, text, cw - 2 * INSET)
    d.add(lambda t: f'<line x1="24" y1="96.5" x2="936" y2="96.5" stroke="{t["line"]}"/>')
    pw, gap = 210, 24
    pkgs = [("ParachuteCore", "Prompt, tools, conversation, LLM client."), ("ParachuteVision", "Change map, settling, keyframes."),
            ("ParachuteVoice", "Audio, voice activity, speech to text."), ("ParachuteD1", "Client for the d1 service.")]
    for i, (name, text) in enumerate(pkgs):
        x = 24 + i * (pw + gap)
        d.box(x, 236, pw, 84, name, text, caps=False)
        # The app uses every package: one bus under it.
        d.connect([(x + pw / 2, 210), (x + pw / 2, 236)])
        if i < 3:
            d.connect([(x + pw / 2, 320), (x + pw / 2, 372)])
    d.connect([(480, 184), (480, 210)], end=False)
    d.connect([(24 + pw / 2, 210), (24 + 3 * (pw + gap) + pw / 2, 210)], end=False)
    kit_w = 3 * pw + 2 * gap
    d.box(24, 372, kit_w, 66, "ParachuteKit", "Shared types: actions, the UI graph, overlay commands, vision events.", caps=False)
    x = 24 + 3 * (pw + gap)
    d.box(x, 372, pw, 66, "d1 service", "Python, on 127.0.0.1:9931.", caps=False)
    d.connect([(x + pw / 2, 320), (x + pw / 2, 372)], "HTTP", (x + pw / 2 + 8, 352))
    d.connect([(x + 24, 320), (x + 24, 346), (24 + kit_w - 40, 346), (24 + kit_w - 40, 372)])
    return d


DIAGRAMS = [overview, turn, screen_graph, modules]


def font_css(path: Path, family: str, chars: set) -> str:
    from fontTools import subset
    from fontTools.ttLib import TTFont
    font = TTFont(str(path))
    s = subset.Subsetter(subset.Options(layout_features=["kern", "tnum"], flavor="woff2"))
    s.populate(text="".join(sorted(chars)) + " ")
    s.subset(font)
    font.flavor = "woff2"
    buf = io.BytesIO()
    font.save(buf)
    data = base64.b64encode(buf.getvalue()).decode()
    return f"@font-face{{font-family:{family};src:url(data:font/woff2;base64,{data}) format('woff2')}}"


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--mono", type=Path, required=True, help="Commit Mono Regular (otf or ttf)")
    ap.add_argument("--sans", type=Path, required=True, help="Inter Display Regular (otf or ttf)")
    args = ap.parse_args()
    Metrics.load(args.sans)
    for make in DIAGRAMS:
        d = make()
        # Both fonts get every character the diagram uses (and its capitals): simple, and still small.
        chars = d.chars | {c.upper() for c in d.chars}
        fonts = font_css(args.mono, MONO, chars) + font_css(args.sans, SANS, chars)
        for theme, colors in THEMES.items():
            suffix = "" if theme == "light" else "-dark"
            (OUT / f"{d.name}{suffix}.svg").write_text(d.svg(colors, fonts))
            print(f"wrote docs/diagrams/{d.name}{suffix}.svg")


if __name__ == "__main__":
    main()
