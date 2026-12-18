#!/usr/bin/env python3
"""OpenAI-совместимый шлюз — работает ВНУТРИ контейнера arcgenctl-api (host net).

Контейнер сам на сети хоста, поэтому движок доступен напрямую: build workflow
(qwen_wf.py из примонтированного репо) → POST /prompt → poll /history → GET /view.
Никаких podman-exec/stdin — они нужны только CLI-пути arcctl. stdlib only.

Endpoints:
  GET  /v1/models                     — профили (можно передавать в "model")
  POST /v1/images/generations         — {prompt, model?, size "WxH"?, n?, seed?, steps?}
  POST /v1/images/edits               — multipart: image, prompt, (model?, seed?, steps?)
  POST /v1/images/variations          — то же, что edits (наш edit — инструкция+картинка)
  GET  /v1/files/<name>               — раздача результата (url в ответе)
Ответ всегда содержит и b64_json, и url; size у edits игнорируется
(выходной latent = размер референса — механика TextEncodeQwenImage21).
Параллельные запросы — обычная очередь движка (prompt_id у каждого свой).
"""
import argparse
import base64
import json
import os
import re
import subprocess
import time
import urllib.error
import urllib.request
import uuid
from email.parser import BytesParser
from email.policy import default as email_policy
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

_HERE = os.path.dirname(os.path.abspath(__file__))
_REPO = os.path.dirname(os.path.dirname(_HERE))  # /app в контейнере, корень репо в dev
ENGINE = os.environ.get("ARC_ENGINE_URL", "http://127.0.0.1:8188").rstrip("/")
PROFILES_DIR = os.environ.get("ARC_PROFILES_DIR", os.path.join(_REPO, "profiles"))
WF_PY = os.environ.get("ARC_WF_PY", os.path.join(_REPO, "core", "py", "qwen_wf.py"))
FILES_DIR = os.environ.get("ARC_FILES_DIR", os.path.join(_REPO, ".data", "output", "api"))
DEFAULT_MODEL = os.environ.get("ARC_DEFAULT_MODEL", "qwen21-int8")
SIZE_RE = re.compile(r"^(\d{3,4})x(\d{3,4})$")
FILE_RE = re.compile(r"^/v1/files/([A-Za-z0-9._-]+)$")
MAX_BODY = 64 << 20
POLL_TIMEOUT = 900


def profiles():
    ids = []
    if os.path.isdir(PROFILES_DIR):
        for p in sorted(os.listdir(PROFILES_DIR)):
            if p.endswith(".sh"):
                m = re.search(r'^ARC_PROFILE_ID="?([\w-]+)', open(os.path.join(PROFILES_DIR, p)).read(), re.M)
                if m:
                    ids.append(m.group(1))
    return ids


def pget(pid, key):
    """Простые KEY=value из файла профиля (без bash-семантики)."""
    try:
        text = open(os.path.join(PROFILES_DIR, pid + ".sh")).read()
    except OSError:
        return None
    m = re.search(rf"^{key}=(.+)$", text, re.M)
    return m.group(1).strip().strip('"').strip("'") if m else None


def profile_params(pid):
    return {
        "cfg": float(pget(pid, "ARC_CFG") or 1.0),
        "steps": int(pget(pid, "ARC_STEPS_DEFAULT") or 8),
        "size": pget(pid, "ARC_SIZE_DEFAULT") or "1024x1024",
        "dit": pget(pid, "ARC_DIT") or "qwen_image_2.1_turbo_int8_convrot.safetensors",
    }


class EngineError(Exception):
    pass


def engine(method, path, body=None, headers=None, timeout=60):
    req = urllib.request.Request(ENGINE + path, data=body, headers=headers or {}, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def build_wf(kind, prompt, seed, steps, cfg, dit, prefix, images=None, w=None, h=None, resolution=None):
    argv = ["python3", WF_PY, kind, "--prompt", prompt, "--seed", str(seed),
            "--steps", str(steps), "--cfg", str(cfg), "--dit", dit, "--prefix", prefix]
    if w is not None:
        argv += ["--w", str(w), "--h", str(h)]
    for im in images or []:
        argv += ["--image", im]
    if resolution is not None:
        argv += ["--resolution", str(resolution)]
    r = subprocess.run(argv, capture_output=True, text=True, timeout=60)
    if r.returncode != 0:
        raise EngineError("wf builder: " + (r.stderr.strip() or "unknown")[-400:])
    return json.loads(r.stdout)


def upload_image(filename, data):
    b = "arcctl" + uuid.uuid4().hex
    body = (f'--{b}\r\nContent-Disposition: form-data; name="image"; filename="{filename}"\r\n'
            f'Content-Type: application/octet-stream\r\n\r\n').encode() + data + f"\r\n--{b}--\r\n".encode()
    resp = engine("POST", "/upload/image", body, {"Content-Type": f"multipart/form-data; boundary={b}"}, 120)
    return json.loads(resp).get("name")


def generate(prompt, seed, steps, cfg, dit, w, h, prefix):
    wf = build_wf("gen", prompt, seed, steps, cfg, dit, prefix, w=w, h=h)
    return submit_and_fetch(wf)


def edit(prompt, seed, steps, cfg, dit, refs, prefix, resolution=None):
    names = []
    for filename, data in refs:
        uname = upload_image(filename, data)
        if not uname:
            raise EngineError("upload failed: пустой ответ движка")
        names.append(uname)
    wf = build_wf("edit", prompt, seed, steps, cfg, dit, prefix, images=names, resolution=resolution)
    return submit_and_fetch(wf)


def submit_and_fetch(wf):
    """Поллинг /history; возвращает имя файла, который движок уже записал в свой
    output-маунт (= ARC_FILES_DIR шлюза). /view не нужен — файл читается с диска."""
    resp = json.loads(engine("POST", "/prompt", json.dumps(wf).encode(),
                             {"Content-Type": "application/json"}, 60))
    if resp.get("node_errors"):
        raise EngineError("workflow rejected: " + json.dumps(resp["node_errors"])[:800])
    pid = resp["prompt_id"]
    deadline = time.time() + POLL_TIMEOUT
    while time.time() < deadline:
        h = json.loads(engine("GET", f"/history/{pid}"))
        e = h.get(pid) or {}
        st = (e.get("status") or {}).get("status_str")
        if st == "success":
            for o in (e.get("outputs") or {}).values():
                for im in o.get("images") or []:
                    return im.get("filename", "")
            raise EngineError("в outputs нет изображения")
        if st == "error":
            raise EngineError("execution failed: " + json.dumps((e.get("status") or {}).get("messages", []))[:800])
        time.sleep(1.5)
    raise EngineError(f"timeout {POLL_TIMEOUT}s — задача не завершилась ({pid})")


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
        try:
            m = FILE_RE.match(self.path)
            f = os.path.join(FILES_DIR, m.group(1)) if m else None
            if self.path == "/v1/models":
                data = [{"id": i, "object": "model", "owned_by": "arcgenctl"} for i in profiles()]
                self._json(200, {"object": "list", "data": data})
            elif self.path == "/v1/health":  # passthrough статов движка (для status/watch)
                stats = json.loads(engine("GET", "/system_stats", timeout=10))
                q = json.loads(engine("GET", "/queue", timeout=10))
                self._json(200, {"system_stats": stats, "queue": q})
            elif f and os.path.isfile(f):
                b = open(f, "rb").read()
                self.send_response(200)
                self.send_header("Content-Type", "image/png")
                self.send_header("Content-Length", str(len(b)))
                self.end_headers()
                self.wfile.write(b)
            else:
                self._error(404, f"no route {self.path}")
        except (urllib.error.URLError, ConnectionError, TimeoutError) as e:
            self._error(503, f"engine unreachable ({ENGINE}): {e}")
        except Exception as e:
            self._error(500, f"{type(e).__name__}: {e}")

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
        except (urllib.error.URLError, ConnectionError, TimeoutError) as e:
            self._error(503, f"engine unreachable ({ENGINE}): {e}")
        except subprocess.TimeoutExpired:
            self._error(504, "wf builder timed out")
        except Exception as e:
            self._error(500, f"{type(e).__name__}: {e}")

    # --- shared params ---

    def _profile(self, model):
        ids = profiles()
        if not model or model == "active":
            return DEFAULT_MODEL
        if model in ids:
            return model
        raise ValueError(f"unknown model '{model}' — available: {', '.join(ids)}")

    def _common(self, req):
        pid = self._profile(req.get("model"))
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
        if size is not None:
            w, h = (int(x) for x in str(size).split("x"))
            if not (256 <= w <= 2560 and 256 <= h <= 2560):
                raise ValueError("size out of range 256..2560")
        return pid, seed, steps, size

    def _emit(self, names, model, t0, seed=None, steps=None):
        data = []
        for n in names:
            b = open(os.path.join(FILES_DIR, n), "rb").read()
            data.append({"b64_json": base64.b64encode(b).decode(), "url": self._url(n)})
        resp = {"created": int(time.time()), "model": model,
                "data": data, "usage": {"total_seconds": round(time.time() - t0, 1)}}
        if seed is not None:
            resp["seed"] = seed  # не OpenAI — для воспроизводимости и CLI
        if steps is not None:
            resp["steps"] = steps
        self._json(200, resp)

    # --- handlers ---

    def _generate(self):
        t0 = time.time()
        req = json.loads(self._body())
        prompt = req.get("prompt")
        if not isinstance(prompt, str) or not prompt.strip():
            raise ValueError("prompt is required")
        pid, seed, steps, size = self._common(req)
        p = profile_params(pid)
        steps = steps or p["steps"]
        size = size or p["size"]
        w, h = (int(x) for x in str(size).split("x"))
        n = req.get("n") or 1
        if not isinstance(n, int) or not 1 <= n <= 8:
            raise ValueError("n must be an integer 1..8")
        names = []
        for i in range(n):
            s = seed if seed is not None else int.from_bytes(os.urandom(6), "big")
            # файл уже записан движком в output-маунт — шлюз своей копии не пишет
            names.append(generate(prompt, s + i, steps, p["cfg"], p["dit"], w, h, f"api/gen-{time.time_ns()}"))
        self._emit(names, pid, t0, seed=s, steps=steps)

    def _edit(self):
        t0 = time.time()
        msg = BytesParser(policy=email_policy).parsebytes(
            b"Content-Type: " + self.headers.get("Content-Type", "").encode() + b"\r\n\r\n" + self._body())
        fields, refs = {}, []
        try:
            for part in msg.iter_parts():
                if part.get_filename():
                    refs.append((part.get_filename(), part.get_payload(decode=True) or b""))
                else:
                    name = part.get_param("name", header="content-disposition")
                    if name:
                        fields[name] = (part.get_payload(decode=True) or b"").decode(errors="replace")
        except Exception as e:
            raise ValueError(f"bad multipart body: {e}")
        prompt = fields.get("prompt", "").strip()
        if not refs or not all(d for _, d in refs):
            raise ValueError("image file is required (multipart field 'image', 1..3 references)")
        if len(refs) > 3:
            raise ValueError("max 3 reference images (repeat multipart field 'image')")
        if not prompt:
            raise ValueError("prompt (instruction) is required")
        pid, seed, steps, _ = self._common(fields)  # size игнорируется: латент строится из референса
        res = fields.get("resolution")
        if res not in (None, ""):
            try:
                res = int(res)
            except (TypeError, ValueError):
                raise ValueError("resolution must be an integer")
            if not 0 <= res <= 2560:
                raise ValueError("resolution must be 0..2560 (0 = native reference size)")
        else:
            res = None  # дефолт билдера — 1024
        p = profile_params(pid)
        steps = steps or p["steps"]
        s = seed if seed is not None else int.from_bytes(os.urandom(6), "big")
        name = edit(prompt, s, steps, p["cfg"], p["dit"], refs, f"api/edit-{time.time_ns()}", resolution=res)
        self._emit([name], pid, t0, seed=s, steps=steps)


def main():
    ap = argparse.ArgumentParser(description="arcctl OpenAI-compatible image gateway (in-container)")
    ap.add_argument("--port", type=int, default=int(os.environ.get("ARC_API_PORT", "8189")))
    ap.add_argument("--bind", default=os.environ.get("ARC_API_BIND", "0.0.0.0"))
    args = ap.parse_args()
    os.makedirs(FILES_DIR, exist_ok=True)
    print(f"arcctl api: http://{args.bind}:{args.port}/v1 — generations/edits/models/files; "
          f"engine={ENGINE}", flush=True)
    ThreadingHTTPServer((args.bind, args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
