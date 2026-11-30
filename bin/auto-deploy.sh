#!/bin/bash
# Hermes 定时任务发布 GitHub main 到腾讯云 SCF（以及阿里云 FC，若该函数仍存在）。
set -euo pipefail
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
cd "$(dirname "$0")/.." || exit 1

git fetch origin main --quiet
target=$(git rev-parse origin/main)
git merge --ff-only --quiet "$target"
if [ "$(git rev-parse HEAD)" != "$target" ] || [ -n "$(git status --porcelain --untracked-files=all -- fc deploy.py)" ]; then
  echo "部署目录和 GitHub main 不一致"
  exit 1
fi

state=".git/parcel-deployed-sha"
scf_state=".git/parcel-scf-deployed-sha"
if [ -f "$state" ] && [ "$(cat "$state")" = "$target" ]; then
  exit 0
fi

# 环境变量统一从 Infisical 取。
# 以前是从阿里云 FC 的函数配置里读，但那个函数 2026-11 已经不存在了，读它会直接失败。
temp_dir=${TMPDIR:-$(python3 -c 'import tempfile; print(tempfile.gettempdir())')}
env_file=$(mktemp "${temp_dir%/}/parcel-deploy-env.XXXXXX")
trap 'rm -f "$env_file"' EXIT
python3 - <<'EOF' > "$env_file"
import json, os, pathlib, shlex, subprocess

PROJECT = "79c61872-d992-44c7-a5ae-d3e70e004e7f"
PATHS = ("/parcel-tracker", "/lifeboard")  # Tablestore 凭据在 /lifeboard 下

merged = {}
for path in PATHS:
    try:
        out = subprocess.run(
            ["infisical", "secrets", "--projectId", PROJECT, "--env", "dev",
             "--path", path, "--plain"],
            capture_output=True, text=True, check=True,
        ).stdout
    except subprocess.CalledProcessError:
        continue
    for line in out.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            merged[key.strip()] = value.strip()

for key, value in merged.items():
    print(f"export {key}={shlex.quote(value)}")

# 阿里云 FC 的 RAM 角色（函数还在时才需要）
try:
    fn = json.loads(subprocess.check_output(
        ["aliyun", "fc", "get-function", "--function-name", "parcel-tracker"],
        stderr=subprocess.DEVNULL,
    ))
    if fn.get("role"):
        print("export PARCEL_ROLE=" + shlex.quote(fn["role"]))
except Exception:
    pass
EOF
chmod 600 "$env_file"
# shellcheck disable=SC1090
source "$env_file"

missing=$(python3 - <<'EOF'
import os
need = ("KUAIDI100_APPCODE", "PARCEL_API_TOKEN", "PARCEL_CALLBACK_SECRET",
        "TABLESTORE_ENDPOINT", "TABLESTORE_INSTANCE")
print(" ".join(k for k in need if not os.getenv(k)))
EOF
)
if [ -n "$missing" ]; then
  echo "❌ 缺少环境变量：$missing"
  exit 1
fi

# 1) 腾讯云 SCF（当前生产入口）
if [ ! -f "$scf_state" ] || [ "$(cat "$scf_state")" != "$target" ]; then
  uv run --quiet deploy.py --target tencent
  echo "$target" > "$scf_state"
  echo "腾讯云 SCF 已部署 ${target:0:7}"
fi

# 2) 阿里云 FC（函数已不存在就跳过，不当作失败）
if aliyun fc get-function --function-name parcel-tracker >/dev/null 2>&1; then
  if out=$(uv run --quiet deploy.py ${PARCEL_ROLE:+--role "$PARCEL_ROLE"} 2>&1); then
    echo "阿里云 FC 已部署 ${target:0:7}"
    echo "$out" | tail -1
  else
    echo "❌ 阿里云 FC 部署失败（${target:0:7}）"
    echo "$out" | tail -15
    exit 1
  fi
else
  echo "阿里云 FC 无 parcel-tracker 函数，跳过"
fi

echo "$target" > "$state"
echo "✅ 已自动部署 ${target:0:7}"