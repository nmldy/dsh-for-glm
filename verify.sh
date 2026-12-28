#!/usr/bin/env bash
# dsh-glm-provider 验证脚本:实测本适配层依赖的上游契约。
# (加固版: API Key 经 curl --config - 从管道传入，不出现在进程命令行参数中，并校验凭据字符集)
#
# 用法:
#   bash verify.sh             # /models 探测 + glm-5.3-flash 最小冒烟(effort=low)
#   bash verify.sh --balance   # 追加只读余额探测
#
# 消耗说明:冒烟请求使用 glm-5.3-flash(effort=low, max_tokens 256),
# 实际消耗通常 < 100 token,费用可忽略。
set -euo pipefail

BASE="https://open.bigmodel.cn/api/paas/v4"
BIZ="https://open.bigmodel.cn/api/biz/account/query-customer-account-report"
HOMEDIR="$(getent passwd "$(id -u)" | cut -d: -f6)"
CRED_FILE="${DSH_CREDENTIALS:-$HOMEDIR/.dsh/.credentials.yaml}"

KEY=""
for NAME in ZAI_CODING_CN_API_KEY ZAI_CN_API_KEY ZHIPU_API_KEY; do
  KEY="$(python3 - "$CRED_FILE" "$NAME" <<'PYEOF'
import re, sys
with open(sys.argv[1], encoding="utf-8") as f:
    text = f.read()
m = re.search(r'^' + re.escape(sys.argv[2]) + r'\s*:\s*(.+)$', text, re.M)
print(m.group(1).strip().strip('"').strip("'") if m else "", end="")
PYEOF
)"
  [ -n "$KEY" ] && break
done
[ -n "$KEY" ] || { echo "error: 凭据未配置( tried ZAI_CODING_CN_API_KEY → ZAI_CN_API_KEY → ZHIPU_API_KEY)" >&2; exit 1; }

# 仅允许常见 API Key 字符，防止凭据内容注入 curl 配置语法
if ! printf '%s' "$KEY" | LC_ALL=C grep -qE '^[A-Za-z0-9._~+/=-]+$'; then
  echo "error: 凭据含非法字符(换行/引号/反斜杠等),已拒绝使用" >&2
  exit 1
fi
# 凭据文件权限提醒(组/其他用户可读时告警)
if [ -f "$CRED_FILE" ]; then
  PERM="$(stat -c %a "$CRED_FILE" 2>/dev/null || true)"
  if [ -n "$PERM" ] && [ $(( (8#$PERM) & 63 )) -ne 0 ]; then
    echo "warn: 凭据文件权限为 $PERM,建议 chmod 600 $CRED_FILE" >&2
  fi
fi

# 凭据仅由 bash 内建 printf 经 stdin 传给 curl --config -，不进入任何外部进程的 argv
curl_auth() {
  printf 'header = "Authorization: %s"\n' "$1" | curl -s --config - "${@:2}"
}

echo "key loaded(${#KEY} chars, 不回显)"

echo
echo "── 1) 模型发现 GET /models ──────────────────────────────"
RESP="$(curl_auth "Bearer $KEY" --max-time 15 "$BASE/models")"
printf '%s' "$RESP" | python3 -c "
import json, sys
d = json.load(sys.stdin)
ids = [m['id'] for m in d.get('data', [])]
print('HTTP 200, 模型数:', len(ids))
print('清单:', ', '.join(ids))
assert len(ids) > 0
"
echo "(注:视觉模型不在 /models 列表,可直接按 id 调用)"

echo
echo "── 2) 冒烟:glm-5.3-flash + reasoning_effort=low ────────"
RESP="$(curl_auth "Bearer $KEY" --max-time 60 "$BASE/chat/completions" \
  -H "Content-Type: application/json" \
  -d '{"model":"glm-5.3-flash","messages":[{"role":"user","content":"1+1=?"}],"max_tokens":256,"thinking":{"type":"enabled","clear_thinking":false},"reasoning_effort":"low"}')"
printf '%s' "$RESP" | python3 -c "
import json, sys
d = json.load(sys.stdin)
msg = d['choices'][0]['message']
print('content:', repr(msg.get('content'))[:60])
u = d.get('usage', {})
print('tokens:', u.get('prompt_tokens'), 'in /', u.get('completion_tokens'), 'out')
assert msg.get('content'), '响应为空'
"
echo "✓ effort 契约生效"

if [ "${1:-}" = "--balance" ]; then
  echo
  echo "── 3) 余额探测(只读)──────────────────────────────────"
  RESP="$(curl_auth "$KEY" --max-time 15 "$BIZ" -H "Content-Type: application/json")"
  printf '%s' "$RESP" | python3 -c "
import json, sys
d = json.load(sys.stdin)
data = d.get('data') or {}
print('可用余额: ¥%.2f' % (data.get('availableBalance') or 0))
print('累计充值: ¥%.2f' % (data.get('rechargeAmount') or 0))
print('累计消费: ¥%.2f' % (data.get('totalSpendAmount') or 0))
assert d.get('success') is True
"
  echo "✓ 余额接口可达(biz 接口:Authorization 直带 key)"
fi

echo
echo "全部验证通过。"
