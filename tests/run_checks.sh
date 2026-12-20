#!/usr/bin/env bash
# Мини-самопроверка обвязки: синтаксис, usage, таблица профилей, валидность JSON
# workflow-билдера. Живые прогоны — на живой копии (start/doctor/gen).
set -uo pipefail
cd "$(dirname "$0")/.."
fail=0
step() { printf '%s... ' "$1"; }
ok() { echo "ok"; }
bad() { echo "FAIL"; fail=1; }

step "bash -n arcctl + core"
bash -n arcctl core/*.sh && ok || bad

step "usage prints command list"
out=$(./arcctl 2>&1 || true)
echo "$out" | grep -q "start \[profile\]" && echo "$out" | grep -q "uninstall" && ok || bad

step "profiles table"
./arcctl profiles | grep -q "qwen21-int8" && ok || bad

step "gateway: compile + profile discovery"
python3 -m py_compile core/py/gateway.py &&
python3 -c "import sys; sys.path.insert(0,'core/py'); import gateway; ids=gateway.profiles(); assert len(ids)==2 and 'qwen21-int8' in ids and 'qwen21-base-int8' in ids, ids" && ok || bad

step "unknown command refused"
if ./arcctl frobnicate >/dev/null 2>&1; then bad; else ok; fi

step "wf builder: gen 1024² valid JSON, 12 nodes, latent from encode node"
python3 core/py/qwen_wf.py gen --prompt "t" --seed 1 --steps 8 --w 1024 --h 1024 > /tmp/wf_gen.json 2>/dev/null
python3 - <<'EOF' && ok || bad
import json
d = json.load(open("/tmp/wf_gen.json"))["prompt"]
assert len(d) == 12, len(d)
assert d["11"]["class_type"] == "SamplerCustomAdvanced"
assert d["11"]["inputs"]["latent_image"] == ["4", 2]  # квадрат: латент от encode-узла
assert d["9"]["inputs"]["steps"] == 8
EOF

step "wf builder: gen 1024x640 → LatentUpscale 512x320 (пиксели, //8 → латент 64x40) → sampler"
python3 core/py/qwen_wf.py gen --prompt "t" --seed 1 --w 1024 --h 640 > /tmp/wf_ns.json 2>/dev/null
python3 - <<'EOF' && ok || bad
import json
d = json.load(open("/tmp/wf_ns.json"))["prompt"]
ups = [k for k, v in d.items() if v["class_type"] == "LatentUpscale"]
assert len(ups) == 1, ups
u = d[ups[0]]["inputs"]
assert (u["width"], u["height"]) == (512, 320), (u["width"], u["height"])  # (w//16)*8: узел сам //8 → латент 64x40
assert d["11"]["inputs"]["latent_image"] == [ups[0], 0]
EOF

step "wf builder: edit 1 ref — images.image_1, LoadImage, resolution default 1024"
python3 core/py/qwen_wf.py edit --prompt "t" --seed 2 --image "x.png" > /tmp/wf_edit.json 2>/dev/null
python3 - <<'EOF' && ok || bad
import json
d = json.load(open("/tmp/wf_edit.json"))["prompt"]
assert d["4"]["inputs"]["resolution"] == 1024
assert d["4"]["inputs"]["images.image_1"] == ["14", 0]
assert d["14"]["class_type"] == "LoadImage" and d["14"]["inputs"]["image"] == "x.png"
EOF

step "wf builder: edit resolution=0 — родное разрешение референса"
python3 core/py/qwen_wf.py edit --prompt "t" --seed 2 --image x.png --resolution 0 > /tmp/wf_edit0.json 2>/dev/null
python3 -c 'import json; d=json.load(open("/tmp/wf_edit0.json"))["prompt"]; assert d["4"]["inputs"]["resolution"] == 0' && ok || bad

step "wf builder: edit 3 refs — images.image_1..3, latent от первого референса"
python3 core/py/qwen_wf.py edit --prompt "t" --seed 2 --image a.png --image b.png --image c.png > /tmp/wf_edit3.json 2>/dev/null
python3 - <<'EOF' && ok || bad
import json
d = json.load(open("/tmp/wf_edit3.json"))["prompt"]
ins = d["4"]["inputs"]
for i, f in ((1, "a.png"), (2, "b.png"), (3, "c.png")):
    assert ins[f"images.image_{i}"] == [str(13 + i), 0], i
    assert d[str(13 + i)]["inputs"]["image"] == f
assert "images.image_4" not in ins
assert d["11"]["inputs"]["latent_image"] == ["4", 2]  # размер = первый референс (узел)
EOF

echo
[ "$fail" = 0 ] && echo "ALL CHECKS PASSED" || echo "CHECKS FAILED"
exit "$fail"
