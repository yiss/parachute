#!/usr/bin/env python3
"""d1-2B sidecar on mlx-vlm, speaking llama.cpp's decision-model API.

    POST /v1/systemone  {"state": str|object|null, "images": ["data:image/jpeg;base64,..."],
                         "files": ["data:video/mp4;base64,..."], "questions": {name: question}}
    GET  /health        {"status": "ok"} once the model is loaded, 503 before

Request and response JSON match `llama serve` (`/v1/systemone`), so clients can switch backends.
Unlike llama.cpp, every d1 question type works here: noul, choice (incl. `multiple`), score, text,
number, date, box and boxes. Responses add `timings` (server-side milliseconds).

The model lives on one worker thread (MLX streams are per thread); HTTP threads decode the JPEGs in
parallel and queue jobs to it. Speech checks take priority over pending image jobs.
"""

from __future__ import annotations

import argparse
import base64
import binascii
import hashlib
import io
import itertools
import json
import os
import queue
import sys
import tempfile
import threading
import time
from collections import OrderedDict
from concurrent.futures import Future
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

MAX_BODY = 64 * 1024 * 1024


class BadRequest(ValueError):
    pass


class Engine:
    """One non-preemptible worker, FIFO within each priority."""

    def __init__(self, model: str, warmup: bool = True, cache_mb: int = 512, feature_cache: int = 8):
        self.model_id = model
        self.jobs = queue.PriorityQueue()
        self.sequence = itertools.count()
        self.ready = threading.Event()
        self.failed: BaseException | None = None
        self.load_s = 0.0
        self._warmup = warmup
        self._cache_mb = cache_mb
        self._feature_cache = feature_cache
        self._keys: list = []
        self.feature_hits = 0
        threading.Thread(target=self._run, name="d1-engine", daemon=True).start()

    def _install_feature_cache(self):
        """Reuse the vision tower's output when the same picture comes back (flags, then a `box`
        or an expectation check on the same keyframe). Keyed by the image bytes' hash."""
        import mlx.core as mx

        model, size = self.model, self._feature_cache
        original = model.d1_features
        cache: OrderedDict = OrderedDict()

        def d1_features(part):
            key = self._keys.pop(0) if self._keys else None
            if key is None or part.get("type") != "image":
                return original(part)
            hit = cache.get(key)
            if hit is not None:
                cache.move_to_end(key)
                self.feature_hits += 1
                return hit
            out = original(part)
            mx.eval(out[1])
            cache[key] = out
            while len(cache) > size:
                cache.popitem(last=False)
            return out

        object.__setattr__(model, "d1_features", d1_features)

    def _run(self):
        try:
            t0 = time.perf_counter()
            import mlx.core as mx
            from mlx_vlm import load

            # MLX keeps freed Metal buffers around; uncapped that grows to ~10 GB for no speed gain.
            mx.set_cache_limit(self._cache_mb << 20)
            self.model, _ = load(self.model_id)
            if self._warmup:
                self._warm()
            if self._feature_cache > 0:
                self._install_feature_cache()
            self.load_s = time.perf_counter() - t0
        except BaseException as e:  # noqa: BLE001 - surfaced through /health
            self.failed = e
            self.ready.set()
            print(f"d1: failed to load {self.model_id}: {e}", file=sys.stderr, flush=True)
            return
        self.ready.set()
        print(f"d1: {self.model_id} ready in {self.load_s:.2f}s", file=sys.stderr, flush=True)
        while True:
            _, _, fut, fn = self.jobs.get()
            if not fut.set_running_or_notify_cancel():
                continue
            try:
                fut.set_result(fn())
            except BaseException as e:  # noqa: BLE001
                fut.set_exception(e)

    def _warm(self):
        # First calls compile Metal kernels; run the shapes we serve so real requests don't pay it.
        from PIL import Image

        img = Image.new("RGB", (1280, 832), (200, 200, 200))
        qs = {
            "a": {"type": "noul", "instructions": "Is a dialog open?"},
            "b": {"type": "choice", "instructions": "Which?", "criteria": {"x": "X", "y": "Y"}},
            "c": {"type": "box", "instructions": "Where is the button?"},
        }
        for _ in range(2):
            self.model.system_one(None, qs, media=[img])
            self.model.system_one("warm up", {"a": qs["a"]})

    def run(self, state, questions, media, keys) -> dict:
        fut: Future = Future()
        enqueued = time.perf_counter()

        def job():
            started = time.perf_counter()
            self._keys = list(keys)
            try:
                out = self.model.system_one(state, questions, media=media or None)
            finally:
                self._keys = []
            out["timings"] = {
                "queue_ms": round((started - enqueued) * 1000, 2),
                "infer_ms": round((time.perf_counter() - started) * 1000, 2),
            }
            return out

        priority = 0 if not media and "command_complete" in questions else 1
        self.jobs.put((priority, next(self.sequence), fut, job))
        return fut.result()


def decode_data(item: str, what: str) -> bytes:
    if not isinstance(item, str):
        raise BadRequest(f"{what} must be a data URL or base64 string")
    if item.startswith("data:"):
        head, sep, item = item.partition(",")
        if not sep or ";base64" not in head:
            raise BadRequest(f"{what}: only base64 data URLs are supported")
    try:
        return base64.b64decode(item, validate=False)
    except (binascii.Error, ValueError) as e:
        raise BadRequest(f"{what}: invalid base64 ({e})") from None


def load_media(body: dict, max_side: int | None, tmp: list[str]) -> tuple[list, list]:
    """The request's pictures (PIL) and videos (temp files), and a cache key per item (None for videos)."""
    from PIL import Image

    media, keys = [], []
    images = body.get("images") or []
    if not isinstance(images, list):
        raise BadRequest('"images" must be an array')
    for i, item in enumerate(images):
        raw = decode_data(item, f"images[{i}]")
        try:
            img = Image.open(io.BytesIO(raw))
            img = img.convert("RGB")
        except Exception as e:  # noqa: BLE001
            raise BadRequest(f"images[{i}]: cannot decode image ({e})") from None
        if max_side and max(img.size) > max_side:
            img.thumbnail((max_side, max_side), Image.Resampling.BICUBIC)
        media.append(img)
        keys.append(hashlib.blake2b(raw, digest_size=16).digest())
    files = body.get("files") or []
    if not isinstance(files, list):
        raise BadRequest('"files" must be an array')
    for i, item in enumerate(files):
        head = item.split(",", 1)[0] if isinstance(item, str) else ""
        if head.startswith("data:image/"):
            raw = decode_data(item, f"files[{i}]")
            media.append(Image.open(io.BytesIO(raw)).convert("RGB"))
            keys.append(hashlib.blake2b(raw, digest_size=16).digest())
            continue
        suffix = ".mp4"
        if head.startswith("data:video/"):
            suffix = "." + head[len("data:video/") :].split(";")[0].replace("quicktime", "mov")
        fd, path = tempfile.mkstemp(prefix="d1-", suffix=suffix)
        with os.fdopen(fd, "wb") as f:
            f.write(decode_data(item, f"files[{i}]"))
        tmp.append(path)
        media.append({"type": "video", "path": path})
        keys.append(None)
    return media, keys


def to_json(obj) -> bytes:
    def default(o):
        try:
            return float(o)
        except (TypeError, ValueError):
            return str(o)

    return json.dumps(obj, default=default, ensure_ascii=False, separators=(",", ":")).encode()


def make_handler(engine: Engine, model_name: str, max_side: int | None):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        disable_nagle_algorithm = True
        server_version = "parachute-d1"

        def log_message(self, fmt, *args):
            if os.environ.get("D1_LOG"):
                super().log_message(fmt, *args)

        def send_json(self, code: int, obj):
            data = to_json(obj)
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def error(self, code: int, message: str, kind: str = "invalid_request_error"):
            self.send_json(code, {"error": {"code": code, "message": message, "type": kind}})

        def do_GET(self):
            path = self.path.split("?")[0]
            if path == "/health":
                if engine.failed:
                    return self.error(500, f"model failed to load: {engine.failed}", "server_error")
                if not engine.ready.is_set():
                    return self.error(503, "Loading model", "unavailable_error")
                return self.send_json(
                    200,
                    {"status": "ok", "backend": "mlx", "model": model_name,
                     "load_s": round(engine.load_s, 2), "feature_cache_hits": engine.feature_hits},
                )
            if path in ("/v1/models", "/models"):
                return self.send_json(
                    200, {"object": "list", "data": [{"id": model_name, "object": "model", "owned_by": "parachute"}]}
                )
            self.error(404, "File Not Found", "not_found_error")

        def do_POST(self):
            t0 = time.perf_counter()
            path = self.path.split("?")[0]
            if path not in ("/v1/systemone", "/systemone"):
                return self.error(404, "File Not Found", "not_found_error")
            length = int(self.headers.get("Content-Length") or 0)
            if length <= 0 or length > MAX_BODY:
                return self.error(400, "request body is empty or too large")
            raw = self.rfile.read(length)
            if engine.failed:
                return self.error(500, f"model failed to load: {engine.failed}", "server_error")
            if not engine.ready.is_set():
                return self.error(503, "Loading model", "unavailable_error")
            tmp: list[str] = []
            try:
                try:
                    body = json.loads(raw)
                except ValueError as e:
                    raise BadRequest(f"invalid JSON: {e}") from None
                if not isinstance(body, dict):
                    raise BadRequest("request body must be a JSON object")
                questions = body.get("questions")
                if not isinstance(questions, dict) or not questions:
                    raise BadRequest('"questions" must be a non-empty object')
                state = body.get("state")
                media, keys = load_media(body, max_side, tmp)
                if state is None and not media:
                    raise BadRequest('"state" is required without images or files')
                decoded = time.perf_counter()
                out = engine.run(state, questions, media, keys)
            except BadRequest as e:
                return self.error(400, str(e))
            except (ValueError, TypeError) as e:
                return self.error(400, str(e))
            except Exception as e:  # noqa: BLE001
                return self.error(500, f"{type(e).__name__}: {e}", "server_error")
            finally:
                for p in tmp:
                    try:
                        os.unlink(p)
                    except OSError:
                        pass
            timings = out.pop("timings", {})
            timings["decode_ms"] = round((decoded - t0) * 1000, 2)
            timings["total_ms"] = round((time.perf_counter() - t0) * 1000, 2)
            self.send_json(
                200,
                {"model": model_name, "answers": out["answers"], "usage": out["usage"], "timings": timings},
            )

    return Handler


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        if isinstance(sys.exc_info()[1], (ConnectionError, TimeoutError)):
            return  # client went away
        super().handle_error(request, client_address)


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--model", default=os.environ.get("D1_MODEL", "LiquidAI/d1-2B-MLX-4bit"),
                   help="local MLX model directory or Hugging Face id")
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=int(os.environ.get("D1_PORT", 9931)))
    p.add_argument("--max-side", type=int, default=int(os.environ.get("D1_MAX_SIDE", 0)) or None,
                   help="downscale images whose longest side exceeds this (default: send as is)")
    p.add_argument("--cache-mb", type=int, default=int(os.environ.get("D1_CACHE_MB", 512)),
                   help="cap on MLX's freed-buffer cache in MiB (default 512)")
    p.add_argument("--feature-cache", type=int, default=8,
                   help="pictures whose vision features are kept for follow-up questions (0 = off)")
    p.add_argument("--no-warmup", action="store_true")
    args = p.parse_args(argv)

    engine = Engine(args.model, warmup=not args.no_warmup, cache_mb=args.cache_mb,
                    feature_cache=args.feature_cache)
    name = Path(args.model).name if os.path.isdir(args.model) else args.model
    httpd = Server((args.host, args.port), make_handler(engine, name, args.max_side))
    print(f"d1: listening on http://{args.host}:{args.port} (mlx, {args.model})", file=sys.stderr, flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()


if __name__ == "__main__":
    main()
