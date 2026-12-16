#!/usr/bin/env python3
"""OpenAI-совместимый шлюз (/v1/images/*) поверх arcctl/ComfyUI на Intel Arc B60.

Конвертирует стандартные запросы в вызовы ./arcctl gen|edit — профиль, веса,
очередь и тайминги остаются в обвязке, здесь только HTTP. Только stdlib.

Endpoints:
  GET  /v1/models                     — доступные профили (можно передавать в "model")
  POST /v1/images/generations         — {prompt, model?, size "WxH"?, n?, seed?, steps?}
  POST /v1/images/edits               — multipart: image, prompt, (model?, seed?, steps?)
  POST /v1/images/variations          — то же, что edits (наш edit — инструкция+картинка)
  GET  /v1/files/<name>               — раздача результата (url в ответе)
Ответ всегда содержит и b64_json, и url; size у edits игнорируется
(выходной latent = размер референса — механика TextEncodeQwenImage21).
"""
import argparse
import base64
import json
import os
import re
import subprocess
import threading
import time
from email.parser import BytesParser
from email.policy import default as email_policy
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ARCCTL = REPO / "arcctl"
API_DIR = REPO / ".data" / "output" / "api"
SIZE_RE = re.compile(r"^(\d{3,4})x(\d{3,4})$")
FILE_RE = re.compile(r"^/v1/files/([A-Za-z0-9._-]+)$")
MAX_BODY = 64 << 20
GEN_LOCK = threading.Lock()  # тело workflow — общий файл в arcctl; параллельные gen недопустимы


def profiles():
    ids = []
    for p in sorted((REPO / "profiles").glob("*.sh")):
        m = re.search(r'^ARC_PROFILE_ID="?([\w-]+)', p.read_text(), re.M)
        if m:
            ids.append(m.group(1))
    return ids


def run_arcctl(args, timeout=900):
    return subprocess.run([str(ARCCTL), *args], capture_output=True, text=True,
                          timeout=timeout, cwd=REPO)


class Handler(BaseHTTPRequestHandler):
    server_version = "arcctl-api/1.0"

    def log_message(self, fmt, *a):
        print(f"[{time.strftime('%H:%M:%S')}]", self.address_string(), fmt % a, flush=True)

    def _json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _error(self, code, msg):
        kind = "invalid_request_error" if code < 500 else "engine_error"
        self._json(code, {"error": {"message": msg, "type": kind, "code": None}})

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0 or n > MAX_BODY:
            raise ValueError(f"content-length must be 1..{MAX_BODY}")
        return self.rfile.read(n)

    def _url(self, name):
        host = self.headers.get("Host", f"localhost:{self.server.server_port}")
        return f"http://{host}/v1/files/{name}"

    # --- routes ---

    def do_GET(self):
        m = FILE_RE.match(self.path)
        if self.path == "/v1/models":
            data = [{"id": i, "object": "model", "owned_by": "arcgenctl"} for i in profiles()]
            self._json(200, {"object": "list", "data": data})
        elif m and (API_DIR / m.group(1)).is_file():
            b = (API_DIR / m.group(1)).read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", "image/png")
            self.send_header("Content-Length", str(len(b)))
            self.end_headers()
            self.wfile.write(b)
        else:
            self._error(404, f"no route {self.path}")

    def do_POST(self):
        try:
            if self.path == "/v1/images/generations":
                self._generate()
            elif self.path in ("/v1/images/edits", "/v1/images/variations"):
                self._edit()
            else:
                self._error(404, f"no route {self.path}")
        except (ValueError, KeyError) as e:
            self._error(400, str(e))
        except EngineError as e:
            self._error(503, str(e))
        except subprocess.TimeoutExpired:
            self._error(504, "generation timed out (900s)")
        except Exception as e:
            self._error(500, f"{type(e).__name__}: {e}")

    # --- shared params ---

    def _profile(self, model):
        ids = profiles()
        if not model or model == "active":
            return None
        if model in ids:
            return model
        raise ValueError(f"unknown model '{model}' — available: {', '.join(ids)}")

    def _common(self, req):
        p = self._profile(req.get("model"))
        seed, steps = req.get("seed"), req.get("steps")
        for name, v, hi in (("seed", seed, 2**47), ("steps", steps, 100)):
            if v in (None, ""):
                continue
            try:
                v = int(v)
            except (TypeError, ValueError):
                raise ValueError(f"{name} must be an integer")
            if not 1 <= v <= hi:
                raise ValueError(f"{name} must be 1..{hi}")
        if seed not in (None, ""):
            seed = int(seed)
        if steps not in (None, ""):
            steps = int(steps)
        size = req.get("size")
        if size is not None and not SIZE_RE.match(str(size)):
            raise ValueError("size must be WxH, e.g. 1024x1024")
        return p, seed, steps, size

    def _emit(self, outs, model, t0):
        data = []
        for f in outs:
            b = f.read_bytes()
            data.append({"b64_json": base64.b64encode(b).decode(), "url": self._url(f.name)})
        self._json(200, {"created": int(time.time()), "model": model or "active",
                         "data": data, "usage": {"total_seconds": round(time.time() - t0, 1)}})

    # --- handlers ---

    def _generate(self):
        t0 = time.time()
        req = json.loads(self._body())
        prompt = req.get("prompt")
        if not isinstance(prompt, str) or not prompt.strip():
            raise ValueError("prompt is required")
        profile, seed, steps, size = self._common(req)
        n = req.get("n") or 1
        if not isinstance(n, int) or not 1 <= n <= 8:
            raise ValueError("n must be an integer 1..8")
        with GEN_LOCK:
            outs = []
            for i in range(n):
                out = API_DIR / f"gen-{time.time_ns()}.png"
                a = ["gen", prompt, "--out", str(out)]
                if profile:
                    a += ["--profile", profile]
                if size:
                    a += ["--size", str(size)]
                if steps is not None:
                    a += ["--steps", str(steps)]
                if seed is not None:
                    a += ["--seed", str(seed + i)]
                r = run_arcctl(a)
                if r.returncode != 0 or not out.is_file():
                    raise EngineError((r.stderr.strip() or r.stdout.strip() or "arcctl gen failed")[-500:])
                outs.append(out)
        self._emit(outs, profile, t0)

    def _edit(self):
        t0 = time.time()
        msg = BytesParser(policy=email_policy).parsebytes(
            b"Content-Type: " + self.headers.get("Content-Type", "").encode() + b"\r\n\r\n" + self._body())
        fields, image = {}, None
        try:
            for part in msg.iter_parts():
                name = part.get_param("name", header="content-disposition")
                if part.get_filename() and image is None:
                    image = part.get_payload(decode=True)
                elif name:
                    fields[name] = (part.get_payload(decode=True) or b"").decode(errors="replace")
        except Exception as e:
            raise ValueError(f"bad multipart body: {e}")
        prompt = fields.get("prompt", "").strip()
        if not image:
            raise ValueError("image file is required (multipart field 'image')")
        if not prompt:
            raise ValueError("prompt (instruction) is required")
        req = {k: v for k, v in fields.items() if k != "prompt"}
        profile, seed, steps, _ = self._common(req)  # size игнорируется: latent = размер референса
        with GEN_LOCK:
            src = API_DIR / f"edit-in-{time.time_ns()}"
            src.write_bytes(image)
            out = API_DIR / f"edit-{time.time_ns()}.png"
            a = ["edit", str(src), prompt, "--out", str(out)]
            if profile:
                a += ["--profile", profile]
            if steps is not None:
                a += ["--steps", str(steps)]
            if seed is not None:
                a += ["--seed", str(seed)]
            r = run_arcctl(a)
            src.unlink(missing_ok=True)
            if r.returncode != 0 or not out.is_file():
                raise EngineError((r.stderr.strip() or r.stdout.strip() or "arcctl edit failed")[-500:])
        self._emit([out], profile, t0)


class EngineError(Exception):
    pass


def main():
    ap = argparse.ArgumentParser(description="arcctl OpenAI-compatible image gateway")
    ap.add_argument("--port", type=int, default=int(os.environ.get("ARC_API_PORT", "8189")))
    ap.add_argument("--bind", default=os.environ.get("ARC_API_BIND", "0.0.0.0"))
    args = ap.parse_args()
    API_DIR.mkdir(parents=True, exist_ok=True)
    print(f"arcctl api: http://{args.bind}:{args.port}/v1 — generations/edits/models/files "
          f"(Ctrl+C — останов; стек поднимается отдельно: arcctl start)", flush=True)
    ThreadingHTTPServer((args.bind, args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
