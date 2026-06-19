#!/bin/bash
###############################################################################
# 客户端侧接入：把本机 ClawWorks(openclaw 网关) 连到云端 xiaozhi-server 的桥。
# 在装了 ClawWorks 客户端、且客户端正在运行的那台电脑上执行。
#
# 做的事：① 调服务端 admin API 签发【无状态】bridge token（补丁 0003，重启不失效）
#         ② 把 channels.xiaozhi 写进 openclaw 配置（serverUrl/bridgeId/token/defaultAgentId）
#         ③ 插件加白名单并启用；④ 重启本机网关（kill→watchdog 重拉）使配置生效。
#
# 之后：对小智说话 → 云端 ASR → 桥 → 本机数字员工执行 → TTS 回音箱。
# 前提：服务端已部署(deploy-xiaozhi-vefaas.sh) + APIG 路由就绪 + admin_key 一致。
#
# 用法：
#   PUBLIC_DOMAIN=sd8p3ql64iipglqioo3g0.apigateway-cn-shanghai.volceapi.com \
#   OPENCLAW_ADMIN_KEY=<与服务端一致> AGENT_ID=main \
#   ./setup-clawworks-bridge.sh
###############################################################################
set -euo pipefail
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info(){ echo -e "${BLUE}[INFO]${NC} $1"; }; ok(){ echo -e "${GREEN}[OK]${NC} $1"; }
warn(){ echo -e "${YELLOW}[WARN]${NC} $1"; }; fail(){ echo -e "${RED}[FAIL]${NC} $1"; exit 1; }

: "${PUBLIC_DOMAIN:?需 PUBLIC_DOMAIN(APIG 公网域名, 无 https://)}"
: "${OPENCLAW_ADMIN_KEY:?需 OPENCLAW_ADMIN_KEY(与服务端 openclaw_hub.admin_key 一致)}"
AGENT_ID="${AGENT_ID:-main}"
BRIDGE_ID="${BRIDGE_ID:-clawworks-${AGENT_ID}}"
ACCOUNT_ID="${ACCOUNT_ID:-default}"
PROTO="${PUBLIC_PROTO:-https}"; WS_PROTO=$([ "$PROTO" = https ] && echo wss || echo ws)
ADMIN_BASE="${PROTO}://${PUBLIC_DOMAIN}"
BRIDGE_WS_URL="${WS_PROTO}://${PUBLIC_DOMAIN}/openclaw/bridge/ws"

# ── 定位 openclaw 网关 CLI（ClawWorks 自带 node + openclaw.mjs）──
RG="${CLAWWORKS_RESOURCES:-}"
if [[ -z "$RG" ]]; then
  for c in \
    "$HOME/Desktop/Pworkspaces/Clawworks/ClawWorks-Product/ClawWorks/src-tauri/resources-generated" \
    "/Applications/ClawWorks.app/Contents/Resources/resources-generated"; do
    [[ -d "$c" ]] && RG="$c" && break
  done
fi
[[ -n "$RG" ]] || fail "找不到 ClawWorks resources-generated；设 CLAWWORKS_RESOURCES=<路径>"
NODE_BIN="$RG/node/bin/node"
GW_MJS="$RG/runtime/openclaw/node_modules/openclaw/openclaw.mjs"
[[ -x "$NODE_BIN" && -f "$GW_MJS" ]] || fail "缺 node 或 openclaw.mjs（$RG）"
export OPENCLAW_STATE_DIR="${OPENCLAW_STATE_DIR:-$HOME/Library/Application Support/ClawWorks/data}"
oc(){ "$NODE_BIN" "$GW_MJS" "$@"; }
info "openclaw: $(oc --version 2>&1 | head -1) | state=$OPENCLAW_STATE_DIR"

# ── ① 签发无状态 bridge token ──
info "① 签发 bridge token (bridgeId=$BRIDGE_ID, agent=$AGENT_ID)"
RESP=$(curl -sS --max-time 25 -X POST "${ADMIN_BASE}/admin/openclaw/issue-bridge-token" \
  -H "Authorization: Bearer ${OPENCLAW_ADMIN_KEY}" -H "Content-Type: application/json" \
  -d "{\"name\":\"${BRIDGE_ID}\",\"bridgeId\":\"${BRIDGE_ID}\",\"account\":\"${ACCOUNT_ID}\",\"defaultAgentId\":\"${AGENT_ID}\",\"isDefault\":true}")
TOKEN=$(echo "$RESP" | python3 -c "import json,sys;d=json.load(sys.stdin);print(d['token']) if d.get('ok') else sys.exit('issue 失败: '+str(d))")
[[ -n "$TOKEN" ]] || fail "未取到 token：$RESP"
ok "token: ${TOKEN:0:12}…（$([ "$(echo -n "$TOKEN"|tr -cd '.'|wc -c|tr -d ' ')" = 1 ] && echo 无状态签名 || echo 旧式)）"

# ── ② 写 channels.xiaozhi ──
info "② 写入 channels.xiaozhi.accounts.${ACCOUNT_ID}"
oc config set "channels.xiaozhi.accounts.${ACCOUNT_ID}.serverUrl" "$BRIDGE_WS_URL" >/dev/null
oc config set "channels.xiaozhi.accounts.${ACCOUNT_ID}.bridgeId" "$BRIDGE_ID" >/dev/null
oc config set "channels.xiaozhi.accounts.${ACCOUNT_ID}.bridgeToken" "$TOKEN" >/dev/null
oc config set "channels.xiaozhi.accounts.${ACCOUNT_ID}.defaultAgentId" "$AGENT_ID" >/dev/null
oc config set "channels.xiaozhi.accounts.${ACCOUNT_ID}.enabled" true >/dev/null
oc config set "channels.xiaozhi.accounts.${ACCOUNT_ID}.name" "Xiaozhi Voice" >/dev/null
ok "channels.xiaozhi 已写（serverUrl=$BRIDGE_WS_URL）"

# ── ③ 插件白名单 + 启用（@galaxyxieyu/xiaozhi 已 bundled，直接 enable）──
info "③ 插件白名单 + 启用 xiaozhi"
ALLOW=$(oc config get plugins.allow 2>/dev/null | python3 -c "
import json,sys
try: a=json.load(sys.stdin)
except: a=[]
a=a if isinstance(a,list) else []
if 'xiaozhi' not in a: a.append('xiaozhi')
print(json.dumps(a))")
oc config set plugins.allow "$ALLOW" --strict-json >/dev/null
oc plugins enable xiaozhi >/dev/null 2>&1 || warn "plugins enable 提示（多为元数据告警，可忽略）"
ok "xiaozhi 插件已启用"

# ── ④ 重启本机网关使配置生效（CLI gateway restart 在 app 托管下会失败，故 kill→watchdog 重拉）──
info "④ 重启网关（kill→ClawWorks watchdog 重拉）"
GW_PID=$(lsof -nP -iTCP -sTCP:LISTEN -t 2>/dev/null | while read -r pid; do
  ps -o command= -p "$pid" 2>/dev/null | grep -q openclaw && echo "$pid"; done | head -1)
[[ -z "$GW_PID" ]] && GW_PID=$(lsof -nP -iTCP:18789 -sTCP:LISTEN -t 2>/dev/null | head -1)
if [[ -n "$GW_PID" ]]; then kill -TERM "$GW_PID" && ok "已发 SIGTERM 给网关 PID=$GW_PID（watchdog 会用新配置重拉）"
else warn "未找到运行中的网关；请确保 ClawWorks 客户端在运行（它会按新配置连桥）"; fi

echo
ok "完成。校验：curl -H 'Authorization: Bearer \$KEY' ${ADMIN_BASE}/admin/openclaw/inventory  → bridges[].connected=true"
echo "  之后对小智说话即路由到数字员工 ${AGENT_ID}。ClawWorks 客户端需保持运行。"
