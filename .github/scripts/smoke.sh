#!/usr/bin/env bash
# commandcode_server 端到端冒烟:无界面启动 → 鉴权 → 模型列表 → 对话 → 统计。
# 用法: bash .github/scripts/smoke.sh "user_key1 user_key2"(Key 用空格分隔)
set -euo pipefail

CC_KEYS="${1:?usage: smoke.sh <keys>}"
API_KEY="ci-smoke-key"
PORT=18081
BASE="http://127.0.0.1:${PORT}"

fail() {
  echo "::error::$1"
  exit 1
}

echo "::group::启动 commandcode_server"
CC_KEYS="$CC_KEYS" nohup dart run bin/serve.dart --port "$PORT" --api-key "$API_KEY" \
  > serve.log 2>&1 &
SERVER_PID=$!
trap 'kill "$SERVER_PID" 2>/dev/null || true' EXIT

for _ in $(seq 1 60); do
  if curl -fsS "$BASE/health" > /dev/null 2>&1; then break; fi
  sleep 1
done
curl -fsS "$BASE/health" > /dev/null 2>&1 || fail "服务未在 60s 内就绪"
grep -q '已加载 [0-9]\+ 个 Key' serve.log || fail "Key 池为空(CC_KEYS 未传入?)"
echo "::endgroup::"

echo "::group::健康检查与鉴权"
curl -fsS "$BASE/health" | grep -q '"ok"' || fail "health 无 ok 字段"
code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/v1/models")
[ "$code" = "401" ] || fail "无 Key 请求应 401,实际 $code"
code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer wrong' "$BASE/v1/models")
[ "$code" = "401" ] || fail "错误 Key 应 401,实际 $code"
echo "::endgroup::"

echo "::group::模型列表(Provider API,失败回退内置列表)"
curl -fsS -H "Authorization: Bearer $API_KEY" "$BASE/v1/models" > models.json
python3 - <<'PY' || fail "模型列表解析失败"
import json, sys
d = json.load(open('models.json', encoding='utf-8'))
data = d.get('data', [])
sys.exit(0 if data else 1)
PY
echo "模型共 $(python3 -c "import json;print(len(json.load(open('models.json',encoding='utf-8'))['data']))") 个"
echo "::endgroup::"

echo "::group::对话请求(容许上游限流,最多重试 3 次)"
ok=""
for i in 1 2 3; do
  code=$(curl -s -o chat.json -w '%{http_code}' -m 180 \
    -X POST "$BASE/v1/chat/completions" \
    -H "Authorization: Bearer $API_KEY" \
    -H 'Content-Type: application/json' \
    -d '{"model":"deepseek/deepseek-v4-flash","messages":[{"role":"user","content":"hi"}],"max_tokens":5}')
  if [ "$code" = "200" ]; then ok=1; break; fi
  echo "attempt $i -> HTTP $code"
  sleep 10
done
[ -n "$ok" ] || {
  echo "----- chat.json -----"; head -c 500 chat.json; echo; exit 1
}
echo "chat OK: $(head -c 200 chat.json)"
echo "::endgroup::"

echo "::group::统计与日志脱敏"
curl -fsS -H "Authorization: Bearer $API_KEY" "$BASE/local/stats" \
  | python3 -c "import json,sys;d=json.load(sys.stdin);assert d['keys']['total']>0,'no keys';print('keys:',d['keys']['total'],'requests:',d['requests'])"
# 日志里的 Key 只留掩码形态,上传 artifact 前再抹一层
sed -E 's/user_\*\*\*[A-Za-z0-9_-]+/user_***MASKED***/g' serve.log > serve.log.tmp
mv serve.log.tmp serve.log
echo "::endgroup::"

echo "smoke test passed"