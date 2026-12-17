#!/usr/bin/env python3
"""Benchmark a d1 `/v1/systemone` server (the mlx sidecar or `llama serve`) on Parachute's real questions.

    python bench.py --url http://127.0.0.1:9931 --shots <dir> --label mlx-4bit [--box] [--out results.json]

<dir> holds <name>_1280.jpg and <name>_768.jpg screenshots named as in CASES below
(testdata/make-shots.sh renders them from the mocks). Latency is measured client-side over one
keep-alive HTTP connection, so it includes JSON + base64 + JPEG decode, like the app's client.
"""

from __future__ import annotations

import argparse
import base64
import http.client
import json
import statistics
import sys
import time
from pathlib import Path
from urllib.parse import urlparse

SCREEN_KINDS = {
    "browser": "A web browser showing a web page",
    "editor": "A text, document or code editor",
    "chat": "A chat or messaging app",
    "mail": "An email client",
    "calendar": "A calendar app",
    "media": "A photo, video, music or media app",
    "settings": "System settings or an app's preferences",
    "file_manager": "A file manager such as Finder",
    "terminal": "A terminal or command line",
    "other": "Something else",
}
FLAGS = {
    "modal_open": {"type": "noul", "instructions": "Is a modal dialog, sheet, menu or popover open?"},
    "loading": {"type": "noul", "instructions": "Is something still loading, such as a spinner or a progress bar?"},
    "error_visible": {"type": "noul", "instructions": "Is an error message or error page visible?"},
    "screen_kind": {"type": "choice", "instructions": "What is the frontmost app or screen?", "criteria": SCREEN_KINDS},
}
EXPECT = {"expectation_met": {"type": "noul", "instructions": "Did a 'Save As' sheet appear?"}}
INTENT = {
    # Short option descriptions: same accuracy, ~45 ms cheaper than long ones.
    "intent": {
        "type": "choice",
        "instructions": "What is the user doing?",
        "criteria": {
            "command": "Giving a command",
            "correction": "Correcting an earlier request",
            "stop": "Telling it to stop or wait",
            "question": "Asking a question",
            "chitchat": "Small talk or thanks",
        },
    },
    "command_complete": {"type": "noul", "instructions": "Is the utterance finished?"},
    "needs_screen": {"type": "noul", "instructions": "Does it need the screen?"},
}

# image: (modal_open, loading, error_visible, screen_kind, expectation_met)
CASES = {
    "editor_saveas": (1, 0, 0, "editor", 1),
    "editor_plain": (0, 0, 0, "editor", 0),
    "settings_error": (1, 0, 1, "settings", 0),
    "mail_loading": (0, 1, 0, "mail", 0),
    "terminal": (0, 0, 0, "terminal", 0),
    "calendar_menu": (1, 0, 0, "calendar", 0),
    "web_wikipedia": (0, 0, 0, "browser", 0),
    "web_github404": (0, 0, 1, "browser", 0),
}
# transcript: (intent, command_complete)
UTTERANCES = {
    "open safari and search for flights to lisbon": ("command", 1),
    "open safari and search for": ("command", 0),
    "no, not that one, the second link": ("correction", 1),
    "stop stop stop": ("stop", 1),
    "what's on my calendar tomorrow?": ("question", 1),
    "haha that's funny, thanks": ("chitchat", 1),
    "what does this error mean?": ("question", 1),
    "actually make it tuesday instead": ("correction", 1),
    "send an email to anna saying i'll be late and": ("command", 0),
    "wait, hold on": ("stop", 1),
}
# (image, instructions, ground truth (left, top, right, bottom) as fractions)
BOXES = [
    ("editor_saveas", "Where is the Save button?", (0.6561, 0.4084, 0.7156, 0.4338)),
    ("editor_saveas", "Where is the Cancel button?", (0.5899, 0.4084, 0.6495, 0.4338)),
    ("settings_error", "Where is the Try Again button?", (0.5033, 0.4949, 0.5959, 0.5204)),
    ("calendar_menu", "Where is the New Event menu item?", (0.1422, 0.0305, 0.3009, 0.0540)),
    ("web_wikipedia", "Where is the Wikipedia search field?", (0.177, 0.016, 0.443, 0.052)),
]


class Client:
    def __init__(self, url: str):
        u = urlparse(url)
        self.conn = http.client.HTTPConnection(u.hostname, u.port or 80, timeout=120)

    def ask(self, body: dict) -> tuple[float, dict]:
        data = json.dumps(body).encode()
        t0 = time.perf_counter()
        self.conn.request("POST", "/v1/systemone", body=data, headers={"Content-Type": "application/json"})
        resp = self.conn.getresponse()
        raw = resp.read()
        dt = (time.perf_counter() - t0) * 1000
        out = json.loads(raw)
        if resp.status != 200:
            raise RuntimeError(f"HTTP {resp.status}: {out}")
        return dt, out


def stats(xs: list[float]) -> dict:
    xs = sorted(xs)
    q = statistics.quantiles(xs, n=20, method="inclusive") if len(xs) > 1 else [xs[0]] * 19
    return {
        "n": len(xs),
        "p50": round(statistics.median(xs), 1),
        "p95": round(q[18], 1),
        "mean": round(statistics.fmean(xs), 1),
        "min": round(xs[0], 1),
    }


def iou(a, b) -> float:
    ix = max(0.0, min(a[2], b[2]) - max(a[0], b[0]))
    iy = max(0.0, min(a[3], b[3]) - max(a[1], b[1]))
    inter = ix * iy
    union = (a[2] - a[0]) * (a[3] - a[1]) + (b[2] - b[0]) * (b[3] - b[1]) - inter
    return inter / union if union > 0 else 0.0


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--url", default="http://127.0.0.1:9931")
    p.add_argument("--shots", required=True, type=Path)
    p.add_argument("--label", required=True)
    p.add_argument("--rounds", type=int, default=3)
    p.add_argument("--box", action="store_true", help="also run box grounding (mlx backend only)")
    p.add_argument("--sizes", default="1280,768")
    p.add_argument("--only", default="", help="comma-separated scenario prefixes to run (default: all)")
    p.add_argument("--out", type=Path)
    args = p.parse_args()

    client = Client(args.url)
    images = {}
    for name in CASES:
        for size in args.sizes.split(","):
            images[(name, int(size))] = "data:image/jpeg;base64," + base64.b64encode(
                (args.shots / f"{name}_{size}.jpg").read_bytes()
            ).decode()

    # untimed warm-up: one call per shape
    for size in args.sizes.split(","):
        client.ask({"state": None, "images": [images[("editor_plain", int(size))]], "questions": {**FLAGS, **EXPECT}})
    client.ask({"state": "hello", "questions": INTENT})

    results: dict = {"label": args.label, "url": args.url, "scenarios": {}}
    only = [o for o in args.only.split(",") if o]

    def want(name):
        return not only or any(name.startswith(o) for o in only)

    def record(name, lat, server, acc, extra=None):
        r = {"latency_ms": stats(lat), "accuracy": acc}
        if server:
            r["server_infer_ms"] = stats(server)
        if extra:
            r.update(extra)
        results["scenarios"][name] = r
        s = r["latency_ms"]
        print(f"{args.label:12} {name:22} p50 {s['p50']:7.1f}  p95 {s['p95']:7.1f}  mean {s['mean']:7.1f}  acc {acc}",
              flush=True)

    # 1. per-keyframe call: 4 flags + expectation_met, one forward pass
    for size in [int(s) for s in args.sizes.split(",")]:
        for qset_name, qset in (("flags4", FLAGS), ("keyframe5", {**FLAGS, **EXPECT})):
            if not want(qset_name):
                continue
            lat, server, correct, total, tokens = [], [], {}, {}, []
            answers_dump = {}
            for _ in range(args.rounds):
                for name, gt in CASES.items():
                    dt, out = client.ask({"state": None, "images": [images[(name, size)]], "questions": qset})
                    lat.append(dt)
                    tokens.append(out.get("usage", {}).get("input_tokens", 0))
                    if "timings" in out:
                        server.append(out["timings"]["infer_ms"])
                    a = out["answers"]
                    answers_dump[name] = {
                        k: (round(v["noul"], 3) if v["type"] == "noul" else v.get("choice")) for k, v in a.items()
                    }
                    for i, key in enumerate(["modal_open", "loading", "error_visible", "screen_kind", "expectation_met"]):
                        if key not in a:
                            continue
                        got = a[key]["choice"] if key == "screen_kind" else int(a[key]["noul"] >= 0.5)
                        total[key] = total.get(key, 0) + 1
                        correct[key] = correct.get(key, 0) + int(got == gt[i])
            acc = {k: f"{correct[k] // args.rounds}/{total[k] // args.rounds}" for k in total}
            record(f"{qset_name}@{size}", lat, server, acc,
                   {"input_tokens": round(statistics.fmean(tokens)), "answers": answers_dump})

    # 2. expectation_met alone (marginal cost of one check)
    size = int(args.sizes.split(",")[0])
    lat, server, ok = [], [], 0
    for _ in range(10 if want("expect1") else 0):
        for name in ("editor_saveas", "editor_plain"):
            dt, out = client.ask({"state": None, "images": [images[(name, size)]], "questions": EXPECT})
            lat.append(dt)
            if "timings" in out:
                server.append(out["timings"]["infer_ms"])
            ok += int((out["answers"]["expectation_met"]["noul"] >= 0.5) == bool(CASES[name][4]))
    if lat:
        record(f"expect1@{size}", lat, server, f"{ok // 10}/2")

    # 3. text-only intent call
    lat, server, ok_i, ok_c, dump = [], [], 0, 0, {}
    for _ in range(args.rounds if want("intent3") else 0):
        for text, (intent, complete) in UTTERANCES.items():
            dt, out = client.ask({"state": text, "questions": INTENT})
            lat.append(dt)
            if "timings" in out:
                server.append(out["timings"]["infer_ms"])
            a = out["answers"]
            ok_i += int(a["intent"]["choice"] == intent)
            ok_c += int((a["command_complete"]["noul"] >= 0.5) == bool(complete))
            dump[text] = {
                "intent": a["intent"]["choice"],
                "command_complete": round(a["command_complete"]["noul"], 3),
                "needs_screen": round(a["needs_screen"]["noul"], 3),
            }
    n = len(UTTERANCES)
    if lat:
        record("intent3(text)", lat, server,
               {"intent": f"{ok_i // args.rounds}/{n}", "command_complete": f"{ok_c // args.rounds}/{n}"},
               {"answers": dump})

    # 4. box grounding (mlx only). "box_followup" first asks the flags on the same frame
    # (untimed), as the app does; with the sidecar's feature cache the box call skips the vision tower.
    sizes = [int(x) for x in args.sizes.split(",")]
    for scenario in [f"box@{z}" for z in sizes] + [f"box_followup@{sizes[0]}"]:
        size = int(scenario.split("@")[1])
        if not args.box or not want(scenario):
            continue
        lat, server, hits, ious, dump = [], [], 0, [], {}
        rounds = max(1, -(-20 // len(BOXES)))
        for _ in range(rounds):
            for name, instr, gt in BOXES:
                if scenario.startswith("box_followup"):
                    client.ask({"state": None, "images": [images[(name, size)]], "questions": FLAGS})
                dt, out = client.ask({"state": None, "images": [images[(name, size)]],
                                      "questions": {"target": {"type": "box", "instructions": instr}}})
                lat.append(dt)
                if "timings" in out:
                    server.append(out["timings"]["infer_ms"])
                a = out["answers"]["target"]
                b = a.get("box")
                if b:
                    pred = (b["left"], b["top"], b["right"], b["bottom"])
                    cx, cy = (pred[0] + pred[2]) / 2, (pred[1] + pred[3]) / 2
                    hit = gt[0] <= cx <= gt[2] and gt[1] <= cy <= gt[3]
                    hits += int(hit)
                    ious.append(iou(pred, gt))
                    dump[instr] = {"box": [round(v, 3) for v in pred], "iou": round(iou(pred, gt), 2),
                                   "center_hit": hit, "confidence": round(a.get("confidence", 0), 3)}
                else:
                    ious.append(0.0)
                    dump[instr] = {"box": None, "found": a.get("found")}
        record(scenario, lat, server, f"{hits // rounds}/{len(BOXES)} centre hits",
               {"mean_iou": round(statistics.fmean(ious), 2), "answers": dump})

    if args.out:
        args.out.write_text(json.dumps(results, indent=1))


if __name__ == "__main__":
    sys.exit(main())
