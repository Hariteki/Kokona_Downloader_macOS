#!/bin/zsh
# macOS 端到端验收：API 契约、真实站点下载、性能基准、扩展打包/Edge 接管、可选 Swift 测试。
# 用法：tools/macos_e2e.sh [--app=<path>] [--port=16800] [--skip-live] [--skip-perf] [--skip-edge] [--with-swift-tests]
# 环境：PERF_SIZE（默认 32 MB）、PERF_CASES（默认 1,4,8）
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP="${KOKONA_APP:-$ROOT/dist/macos/KokonaDownloader.app}"
PORT="16800"
SKIP_LIVE=0
SKIP_PERF=0
SKIP_EDGE=0
WITH_SWIFT=0
for a in "$@"; do
  case "$a" in
    --app=*) APP="${a#*=}" ;;
    --port=*) PORT="${a#*=}" ;;
    --skip-live) SKIP_LIVE=1 ;;
    --skip-perf) SKIP_PERF=1 ;;
    --skip-edge) SKIP_EDGE=1 ;;
    --with-swift-tests) WITH_SWIFT=1 ;;
    *) echo "[e2e] 未知参数: $a" >&2; exit 2 ;;
  esac
done

API="http://127.0.0.1:$PORT"
# 期望版本取自 App 的 Info.plist（优先）或 VERSION 环境变量
APP_PLIST="$APP/Contents/Info.plist"
EXPECTED_VERSION=""
EXPECTED_BUILD=""
if [[ -f "$APP_PLIST" ]]; then
  EXPECTED_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PLIST" 2>/dev/null || true)"
  EXPECTED_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_PLIST" 2>/dev/null || true)"
fi
if [[ -n "${VERSION:-}" ]]; then
  if [[ -n "$EXPECTED_VERSION" && "$EXPECTED_VERSION" != "$VERSION" ]]; then
    echo "[e2e] App Info.plist CFBundleShortVersionString=$EXPECTED_VERSION 与 VERSION=$VERSION 不一致" >&2
    exit 1
  fi
  if [[ -n "$EXPECTED_BUILD" && "$EXPECTED_BUILD" != "$VERSION" ]]; then
    echo "[e2e] App Info.plist CFBundleVersion=$EXPECTED_BUILD 与 VERSION=$VERSION 不一致" >&2
    exit 1
  fi
  EXPECTED_VERSION="${EXPECTED_VERSION:-$VERSION}"
fi
STATE_DIR="${TMPDIR:-/tmp}/kokona-e2e-$$"
mkdir -p "$STATE_DIR"
STARTED_APP=0

cleanup() {
  if [[ "$STARTED_APP" == "1" ]]; then
    osascript -e 'tell application "KokonaDownloader" to quit' >/dev/null 2>&1 || true
    sleep 2
  fi
  rm -rf -- "$STATE_DIR"
}
trap cleanup EXIT

ping() { curl -s -m 2 "$API/api/ping" >/dev/null 2>&1; }

if ! ping; then
  if [[ ! -d "$APP" ]]; then
    echo "[e2e] 找不到 App: $APP（先运行 tools/macos_package.sh 或传 --app=...）" >&2
    exit 1
  fi
  echo "[e2e] 启动 App: $APP"
  open "$APP"
  STARTED_APP=1
  ok=0
  for _ in $(seq 1 60); do
    if ping; then ok=1; break; fi
    sleep 0.5
  done
  if [[ "$ok" != "1" ]]; then
    echo "[e2e] App 未在 30s 内启动 API" >&2
    exit 1
  fi
fi

SETTINGS="$HOME/Library/Application Support/KokonaDownloader/settings.json"
for _ in $(seq 1 20); do [[ -f "$SETTINGS" ]] && break; sleep 0.25; done
SECRET="$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('apiSecret') or d.get('ApiSecret',''))" "$SETTINGS")"
if [[ -z "$SECRET" ]]; then
  echo "[e2e] 无法从 $SETTINGS 读取密钥" >&2
  exit 1
fi
echo "[e2e] App API 就绪：$API（密钥已读取）"

echo ""
echo "[e2e] [1/5] API 契约冒烟"
python3 - "$API" "$SECRET" "$EXPECTED_VERSION" "$EXPECTED_BUILD" "${VERSION:-}" <<'PY'
import json, sys, urllib.request, urllib.error
api, secret, expected_version, expected_build, version_env = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]

def call(method, path, body=None, headers=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(api + path, data=data, method=method, headers=headers or {})
    if data is not None: req.add_header('Content-Type', 'application/json')
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, json.loads(r.read() or b'null')
    except urllib.error.HTTPError as e:
        return e.code, None

st, b = call('GET', '/api/ping')
assert st == 200 and b.get('ok') is True and b.get('app') == 'KokonaDownloader' and b.get('version'), (st, b)
if expected_version:
    assert b.get('version') == expected_version, ('ping version', b.get('version'), expected_version)
# 仅用 VERSION 校验打包产物时要求 Build 号等于 VERSION；Xcode 直接构建允许独立 Build 号。
if version_env and expected_build:
    assert expected_build == version_env, ('CFBundleVersion', expected_build, version_env)
st, _ = call('GET', '/api/tasks')
assert st == 401, st
st, tasks = call('GET', '/api/tasks', headers={'X-Kokona-Secret': secret})
assert st == 200 and isinstance(tasks, list), st
st, stats = call('GET', '/api/stats', headers={'Authorization': 'Bearer ' + secret})
assert st == 200 and 'downloadSpeed' in stats and 'globalSpeedLimit' in stats, (st, stats)
st, settings = call('GET', '/api/settings', headers={'X-Kokona-Secret': secret})
assert st == 200 and 'defaultDownloadDir' in settings and 'interceptBrowserDownloads' in settings, (st, settings)
st, patch = call('POST', '/api/settings', {'notificationsEnabled': settings['notificationsEnabled']}, headers={'X-Kokona-Secret': secret})
assert st == 200 and patch.get('ok') is True, (st, patch)
print(f'  API 契约冒烟通过（ping version={b.get("version")}/401/tasks/stats/settings patch）')
PY

if [[ "$SKIP_LIVE" == "0" ]]; then
  echo ""
  echo "[e2e] [2/5] 真实站点下载（10 类）"
  node "$ROOT/tools/real_sites_test.mjs" --port="$PORT" --secret="$SECRET" --dir="$STATE_DIR/real"
else
  echo "[e2e] [2/5] 跳过真实站点（--skip-live）"
fi

if [[ "$SKIP_PERF" == "0" ]]; then
  echo ""
  echo "[e2e] [3/5] 性能基准"
  node "$ROOT/tools/perf_bench.mjs" --port="$PORT" --secret="$SECRET" --dir="$STATE_DIR/perf" \
    --size="${PERF_SIZE:-32}" --rate=4 --cases="${PERF_CASES:-1,4,8}"
  cp "$STATE_DIR/perf/report.md" "$ROOT/dist/macos/perf-report.md" 2>/dev/null || true
else
  echo "[e2e] [3/5] 跳过性能基准（--skip-perf）"
fi

echo ""
echo "[e2e] [4/5] 扩展打包"
node "$ROOT/tools/pack_extension.mjs"
if [[ "$SKIP_EDGE" == "0" ]]; then
  echo "[e2e] 真实 Edge 接管下载"
  node "$ROOT/tools/ext_live_e2e.mjs" --secret="$SECRET" --port="$PORT" --downloads="$HOME/Downloads"
  # 清掉浏览器取消扩展下载前在 Downloads 留下的同名原始文件
  find "$HOME/Downloads" -maxdepth 1 -name 'kokona-e2e-*.bin' -delete 2>/dev/null || true
else
  echo "[e2e] 跳过真实 Edge（--skip-edge）"
fi

if [[ "$WITH_SWIFT" == "1" ]]; then
  echo ""
  echo "[e2e] [5/5] Swift API 契约测试"
  swift test --filter "ApiContractTests|ApiServiceTests|ApiConcurrencyGateTests"
else
  echo ""
  echo "[e2e] [5/5] 跳过 Swift API 测试（--with-swift-tests 开启）"
fi

echo ""
echo "[e2e] 全部验收项完成"
