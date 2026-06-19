#!/bin/bash
###############################################################################
# xiaozhi-server → VeFaaS 部署（单实例高并发/大规格），对齐 ClawWorks scripts/deploy.sh
# 流程：写配置 → 应用补丁 0001-0004 → Docker Build(amd64) → Push gamevallies-repo → create/update 函数 → 等同步 → Release
# ⚠️ 必须 exclusive_mode=False + max_concurrency=50（非独占）：独占会锁并发=1 → 平台多实例 → 桥/设备分裂、relay 失败。
#
# 在 ClawWorks fork 的 xiaozhi-esp32-server 仓库根运行（仓库根有 Dockerfile-server）。
# 复用 ClawWorks-portal/.env 的火山凭据；首跑会 create 新函数，之后 update。
# ⚠️ WebSocket 公网入口：VeFaaS 不原生支持 WS → 用火山「全站加速(DCDN)」加速域名开启 WebSocket(超时900s)、回源到本 VeFaaS 函数(一次性，控制台配)。
#
# 用法：
#   XIAOZHI_ENV=/path/to/ClawWorks-portal/.env \
#   OPENCLAW_ADMIN_KEY=<强随机> DASHSCOPE_API_KEY=<sk-...> PUBLIC_DOMAIN=xiaozhi.clawworks.cn \
#   ./deploy-xiaozhi-vefaas.sh
###############################################################################
set -euo pipefail
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info(){ echo -e "${BLUE}[INFO]${NC} $1"; }; ok(){ echo -e "${GREEN}[OK]${NC} $1"; }
warn(){ echo -e "${YELLOW}[WARN]${NC} $1"; }; fail(){ echo -e "${RED}[FAIL]${NC} $1"; exit 1; }

# ── 配置 ──
REGION="cn-shanghai"
REGISTRY="gamevallies-repo-cn-shanghai.cr.volces.com"
IMAGE_REPO="${REGISTRY}/gamevallies/xiaozhi-server"
FUNC_NAME="${FUNC_NAME:-xiaozhi-server}"
FUNC_ID="${FUNC_ID:-}"                       # 留空=首次 create；已建则填 id 走 update
# 单实例大规格（按需调）
CPU_MILLI="${CPU_MILLI:-4000}"               # 4 vCPU
MEMORY_MB="${MEMORY_MB:-8192}"               # 8 GB
REQUEST_TIMEOUT="${REQUEST_TIMEOUT:-1800}"   # VeFaaS 上限 1800（设 3600 会 InvalidParameter）
# VPC（复用现有函数，确保能连 RDS/Redis + DashScope）
VPC_ID="${VPC_ID:-vpc-7uh247krgohs72200skd7y04}"
SUBNET_IDS="${SUBNET_IDS:-subnet-33guvcwoe43y86k70bqnvis8n}"
SG_IDS="${SG_IDS:-sg-7uh24dhusuf472200rliec4v}"

XIAOZHI_ENV="${XIAOZHI_ENV:-../ClawWorks-portal/.env}"
[[ -f "$XIAOZHI_ENV" ]] && { set -a; source "$XIAOZHI_ENV"; set +a; } || fail "找不到火山凭据 .env: $XIAOZHI_ENV"
export VOLCENGINE_REGISTRY_USERNAME="${VOLCENGINE_REGISTRY_USERNAME:-${VOLCENGINE_ACCESS_KEY:-}}"
export VOLCENGINE_REGISTRY_PASSWORD="${VOLCENGINE_REGISTRY_PASSWORD:-${VOLCENGINE_SECRET_KEY:-}}"
: "${VOLCENGINE_ACCESS_KEY:?}"; : "${VOLCENGINE_SECRET_KEY:?}"
: "${OPENCLAW_ADMIN_KEY:?需设 OPENCLAW_ADMIN_KEY(非空)}"; : "${DASHSCOPE_API_KEY:?需设 DASHSCOPE_API_KEY}"
PUBLIC_DOMAIN="${PUBLIC_DOMAIN:-xiaozhi.clawworks.cn}"
command -v docker &>/dev/null && docker info &>/dev/null || fail "Docker 未运行"
python3 -c "import volcenginesdkvefaas" 2>/dev/null || python3 -m pip install volcengine-python-sdk -q

# ── 写入 standalone 云配置(烧进镜像) ──
info "[0/6] 生成 data/.config.yaml（standalone + 云 DashScope）"
mkdir -p main/xiaozhi-server/data
cat > main/xiaozhi-server/data/.config.yaml <<YAML
server:
  ip: 0.0.0.0
  port: 8001               # 设备 WS 内部端口（被 aiohttp 反代，见补丁 0004 单端口）
  http_port: 8000          # = VeFaaS 函数端口；aiohttp 占用，原生服务 OTA/桥/admin
  ws_proxy: true           # 开启 /xiaozhi/v1/ → 内部 8001 反代（VeFaaS 单端口必需）
  websocket: wss://${PUBLIC_DOMAIN}/xiaozhi/v1/
  vision_explain: https://${PUBLIC_DOMAIN}/mcp/vision/explain
# ⚠️ 不要写 read_config_from_api（它是布尔标志；写成 dict 会被校验当 truthy → 启动报"配置混用"）
openclaw_hub:
  enabled: true
  admin_key: "${OPENCLAW_ADMIN_KEY}"     # 非空；同时是无状态 token 的 HMAC 签名密钥（补丁 0003）
  bridge_ws_path: /openclaw/bridge/ws
  relay_chat: true                       # 每句语音转发给 ClawWorks 数字员工（无需口令）
  fallback_to_local_on_error: true       # 未连 ClawWorks 时回退本地 qwen，不破坏语音
  default_account: default
selected_module:
  VAD: SileroVAD            # 模型已随 server-base 镜像自带
  ASR: AliyunBLStreamASR    # 百炼实时 ASR(无需本地模型)，避免 FunASR/SenseVoice 模型缺失致启动失败
  LLM: AliLLM               # dashscope compatible-mode + qwen，用 DASHSCOPE key
  TTS: AliBLTTS             # 百炼 cosyvoice 流式，与 ASR/LLM 同走 dashscope（EdgeTTS 连微软国内不可达）
  Memory: nomem
  Intent: nointent
ASR:
  AliyunBLStreamASR:
    type: aliyunbl_stream
    api_key: "${DASHSCOPE_API_KEY}"
LLM:
  AliLLM:
    type: openai
    base_url: https://dashscope.aliyuncs.com/compatible-mode/v1
    model_name: qwen-plus
    api_key: "${DASHSCOPE_API_KEY}"
TTS:
  AliBLTTS:
    type: alibl_stream
    api_key: "${DASHSCOPE_API_KEY}"
    model: "cosyvoice-v2"
    voice: "longcheng_v2"
    output_dir: tmp/
YAML
info "config: ASR=AliyunBLStreamASR / LLM=AliLLM(qwen) / TTS=AliBLTTS(cosyvoice) / VAD=SileroVAD；单端口(8000)+relay_chat 已开"

# ── 应用 ClawWorks fork 加固/适配补丁（幂等：已应用则跳过）──
info "[0.5] 应用补丁 0001-0004"
PATCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/patches"
for p in 0001-p0-openclaw-admin-auth 0002-p1-configurable-cors-origin 0003-stateless-bridge-token 0004-vefaas-single-port-proxy; do
  pf="${PATCH_DIR}/${p}.patch"
  [[ -f "$pf" ]] || { warn "缺补丁 $pf，跳过"; continue; }
  if git apply --check "$pf" 2>/dev/null; then git apply "$pf" && ok "应用 $p"
  elif git apply --check --reverse "$pf" 2>/dev/null; then info "$p 已应用，跳过"
  else warn "$p 无法干净应用（可能源码已变），请人工核对"; fi
done

# ── Build + Push ──
info "[1/6] 构建镜像(amd64)…(基础镜像多 GB, 首次较慢)"
docker build --platform linux/amd64 -f Dockerfile-server -t xiaozhi-server:latest . || fail "构建失败"
TAG="test-$(date +%s)"; FULL_IMAGE="${IMAGE_REPO}:${TAG}"
info "[2/6] 标签: ${TAG}"
info "[3/6] 推送 CR…"
echo "${VOLCENGINE_REGISTRY_PASSWORD}" | docker login "${REGISTRY}" -u "${VOLCENGINE_REGISTRY_USERNAME}" --password-stdin || fail "CR 登录失败"
docker tag xiaozhi-server:latest "${FULL_IMAGE}"; docker push "${FULL_IMAGE}" || fail "推送失败"
ok "镜像: ${FULL_IMAGE}"

# ── create/update 函数 + release ──
info "[4-6/6] create/update VeFaaS 函数(单实例高并发 ${CPU_MILLI}m/${MEMORY_MB}MB, max_concurrency=50) + release"
python3 - "$FUNC_NAME" "$FUNC_ID" "$FULL_IMAGE" "$REGION" "$CPU_MILLI" "$MEMORY_MB" "$REQUEST_TIMEOUT" "$VPC_ID" "$SUBNET_IDS" "$SG_IDS" <<'PY'
import sys,os,time,warnings; warnings.filterwarnings('ignore')
import volcenginesdkcore, volcenginesdkvefaas as V
name,fid,image,region,cpu,mem,rto,vpc,subnets,sgs = sys.argv[1:11]
c=volcenginesdkcore.Configuration(); c.ak=os.environ['VOLCENGINE_ACCESS_KEY']; c.sk=os.environ['VOLCENGINE_SECRET_KEY']; c.region=region
api=V.VEFAASApi(volcenginesdkcore.ApiClient(c))
sac=dict(username=os.environ.get('VOLCENGINE_REGISTRY_USERNAME'),password=os.environ.get('VOLCENGINE_REGISTRY_PASSWORD'))
vpc_cfg=V.VpcConfigForCreateFunctionInput(enable_vpc=True,enable_shared_internet_access=True,vpc_id=vpc,subnet_ids=subnets.split(','),security_group_ids=sgs.split(','))
if not fid:
    print("  create_function …")
    r=api.create_function(V.CreateFunctionRequest(
        name=name, runtime='native/v1', source_type='image', source=image,
        source_access_config=V.SourceAccessConfigForCreateFunctionInput(**sac),
        command='python app.py', port=8000,
        cpu_milli=int(cpu), memory_mb=int(mem),
        exclusive_mode=False, max_concurrency=50,   # 单实例高并发：桥 WS+设备 WS+admin 同实例(共享内存 relay)
        request_timeout=int(rto), initializer_sec=180,                # ⚠️ exclusive_mode=True 会锁 max_concurrency=1 → 多实例分裂、relay 失败
        vpc_config=vpc_cfg, description='xiaozhi-server realtime (single-instance, stateless bridge token)'))
    fid=r.id; print(f"  [OK] 新建函数 id={fid}  ★记下它，去 APIG 加路由拿公网URL")
else:
    print(f"  update_function id={fid} …")
    api.update_function(V.UpdateFunctionRequest(id=fid, source_type='image', source=image,
        source_access_config=V.SourceAccessConfigForUpdateFunctionInput(**sac),
        exclusive_mode=False, max_concurrency=50))   # 确保旧函数重部署时也修正为单实例高并发
    print("  [OK] 更新成功")
print("  等待镜像同步…")
for i in range(40):
    time.sleep(5)
    try:
        s=api.get_image_sync_status(V.GetImageSyncStatusRequest(function_id=fid,source=image))
        st=(getattr(s,'status','') or '').lower()
        if st=='succeeded': print(f"  [OK] 同步完成 ({(i+1)*5}s)"); break
        print(f"    …{st} [{(i+1)*5}s]")
    except Exception as e: print(f"    …{e}")
else: print("  [FAIL] 同步超时"); sys.exit(1)
api.release(V.ReleaseRequest(function_id=fid, revision_number=0)); print("  [OK] 已发布")
print(f"\n  函数 id={fid}  规格={cpu}m/{mem}MB 单实例高并发(max_concurrency=50)\n  下一步：APIG 加路由 → 域名 {os.environ.get('PUBLIC_DOMAIN','')} 的 /xiaozhi/v1/ 等 → 测 WS")
PY
ok "VeFaaS 部署流程结束（公网 URL 需 APIG 路由）"
