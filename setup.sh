#!/bin/bash
set -u

GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; MAGENTA='\033[0;35m'; RED='\033[0;31m'; NC='\033[0m'

MIN_OLLAMA="0.40.13"
PORT=11434
PROXY_PORT=11435
CTX="${CTX:-32768}"   # 32K để chứa bộ tool MCP của Rustudio; hạ 8192 nếu RAM yếu

SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"
die() { echo -e "${RED}❌ $1${NC}"; exit 1; }

case "$(uname -m)" in
    x86_64) ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    *) die "CPU không hỗ trợ" ;;
esac

ollama_version() { ollama -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | tail -n 1; }
version_lt() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]; }

install_cloudflared() {
    curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${ARCH}.deb" -o /tmp/cf.deb \
        && $SUDO dpkg -i /tmp/cf.deb >/dev/null && echo -e "${GREEN}✔ Cloudflared OK${NC}"
    rm -f /tmp/cf.deb
}

install_ollama() {
    local prefix="/usr"; [ "$(command -v ollama)" = "/usr/local/bin/ollama" ] && prefix="/usr/local"
    curl -fL "https://ollama.com/download/ollama-linux-${ARCH}.tar.zst" -o /tmp/o.tar.zst || return 1
    zstd -tq /tmp/o.tar.zst || return 1
    $SUDO rm -rf "${prefix}/lib/ollama"
    $SUDO tar --zstd -C "$prefix" -xf /tmp/o.tar.zst || return 1
    rm -f /tmp/o.tar.zst; hash -r
}

install_proxy() {
    $SUDO apt-get install -y -qq python3 >/dev/null
    cat <<'EOF' | $SUDO tee /usr/local/bin/ollama-ctx-proxy.py >/dev/null
#!/usr/bin/env python3
import http.server, urllib.request, urllib.error, json, os
OLLAMA_URL = "http://127.0.0.1:11434"
PROXY_PORT = int(os.environ.get("PROXY_PORT", "11435"))
NUM_CTX = int(os.environ.get("OLLAMA_CONTEXT_LENGTH", "32768"))
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        l = int(self.headers.get('Content-Length', 0))
        body = self.rfile.read(l)
        try:
            d = json.loads(body)
            if "messages" in d:
                d.setdefault("options", {})["num_ctx"] = NUM_CTX
                body = json.dumps(d).encode()
        except: pass
        req = urllib.request.Request(f"{OLLAMA_URL}{self.path}", data=body, method="POST")
        for k,v in self.headers.items():
            if k.lower() not in ("host","content-length"): req.add_header(k,v)
        try:
            with urllib.request.urlopen(req, timeout=300) as r:
                self.send_response(r.status)
                for k,v in r.getheaders():
                    if k.lower()!="transfer-encoding": self.send_header(k,v)
                self.end_headers(); self.wfile.write(r.read())
        except urllib.error.HTTPError as e:
            self.send_response(e.code); self.end_headers(); self.wfile.write(e.read())
        except Exception as e:
            self.send_response(500); self.end_headers(); self.wfile.write(str(e).encode())
    def do_GET(self):
        req = urllib.request.Request(f"{OLLAMA_URL}{self.path}")
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                self.send_response(r.status)
                for k,v in r.getheaders():
                    if k.lower()!="transfer-encoding": self.send_header(k,v)
                self.end_headers(); self.wfile.write(r.read())
        except: self.send_response(502); self.end_headers()
    def log_message(self,*a): pass
if __name__=="__main__":
    http.server.ThreadingHTTPServer(("127.0.0.1", PROXY_PORT), H).serve_forever()
EOF
    $SUDO chmod +x /usr/local/bin/ollama-ctx-proxy.py
}

ensure_ctx() {
    local base="$1" name="${1}-ctx${CTX}"
    ollama list 2>/dev/null | awk '{print $1}' | grep -qx "$name" && { echo "$name"; return 0; }
    cat <<EOF > /tmp/Modelfile.ctx
FROM ${base}
PARAMETER num_ctx ${CTX}
EOF
    if ollama create "$name" -f /tmp/Modelfile.ctx --force >/dev/null 2>&1; then
        rm -f /tmp/Modelfile.ctx; echo "$name"; return 0
    fi
    rm -f /tmp/Modelfile.ctx; echo "$base"
}

clear 2>/dev/null
echo -e "${CYAN}===========================================================${NC}"
echo -e "${GREEN} 🎮 ROBLOX RUSTUDIO AI - KHO 18 MODEL NHỎ (≤4B) + PROXY 32K ${NC}"
echo -e "${CYAN}===========================================================${NC}"
echo -e "RAM: $(free -h | awk 'NR==2{print $7}') / $(free -h | awk 'NR==2{print $2}') | CTX=${CTX}"

$SUDO apt-get update -qq || true
$SUDO apt-get install -y -qq curl zstd tar procps python3 || die "Thiếu gói nền tảng"

command -v cloudflared &>/dev/null || install_cloudflared
if ! command -v ollama &>/dev/null || version_lt "$(ollama_version)" "$MIN_OLLAMA"; then
    install_ollama || die "Lỗi cài Ollama"
fi
install_proxy

$SUDO systemctl stop ollama 2>/dev/null || true
$SUDO pkill -9 -x ollama 2>/dev/null || true
$SUDO pkill -9 -f ollama-ctx-proxy 2>/dev/null || true
$SUDO pkill -9 -f "cloudflared tunnel" 2>/dev/null || true
sleep 2

export OLLAMA_HOST="127.0.0.1:${PORT}"
export OLLAMA_CONTEXT_LENGTH="${CTX}"
export OLLAMA_MAX_LOADED_MODELS=1
export OLLAMA_NUM_PARALLEL=1
nohup ollama serve > /tmp/ollama.log 2>&1 &

for _ in {1..30}; do curl -fs "http://127.0.0.1:${PORT}/api/version" &>/dev/null && break; sleep 1; done

export PROXY_PORT="${PROXY_PORT}"
nohup python3 /usr/local/bin/ollama-ctx-proxy.py > /tmp/proxy.log 2>&1 &
sleep 2

nohup cloudflared tunnel --url "http://localhost:${PROXY_PORT}" \
    --http-host-header="localhost:${PROXY_PORT}" > /tmp/tunnel.log 2>&1 &

TUNNEL_URL=""
for _ in {1..30}; do
    TUNNEL_URL=$(grep -o 'https://[-0-9a-z]*\.trycloudflare\.com' /tmp/tunnel.log 2>/dev/null | grep -v '//api\.' | head -n 1)
    [ -n "$TUNNEL_URL" ] && break; sleep 1
done

echo -e "\n${GREEN}✅ Base URL: ${TUNNEL_URL}/v1${NC}"
echo -e "👉 API Key: ollama | Model ID: chọn số bên dưới (vd: 1 -> qwen2.5-coder:3b-ctx${CTX})"

# CHỈ GIỮ MODEL ≤4B TỐI ƯU ROBLOX / AGENT
MODELS=( ""
    qwen2.5-coder:3b qwen2.5-coder:1.5b deepseek-coder:1.3b codegemma:2b starcoder2:3b
    qwen3.5:4b qwen3.5:2b qwen2.5:3b llama3.2:3b llama3.2:1b
    gemma3:4b gemma2:2b phi3.5:3.8b granite4.2:3b lfm3:1.7b
    deepseek-r1:1.5b qwen2.5:1.5b gemma4:e2b-it-qat
)
INFO=( ""
    "1.9 GB - ⭐ Tốt nhất cho Luau, đủ thông minh, chạy mượt 7GB"
    "1.0 GB - Siêu nhẹ, code nhanh, ít lỗi vặt"
    "0.8 GB - Sửa lỗi ngắn, viết hàm cơ bản"
    "1.6 GB - Hoàn thiện script nhanh"
    "1.7 GB - Hiểu cấu trúc script"
    "3.4 GB - ⭐ Agent MCP tốt, hiểu ngữ cảnh"
    "2.7 GB - Bản nhẹ, nhanh"
    "1.9 GB - Đa năng, tiếng Việt khá"
    "2.0 GB - Tool calling tốt"
    "1.3 GB - Phản hồi cực nhanh"
    "3.3 GB - Google, sinh ý tưởng game"
    "1.6 GB - NPC, hội thoại"
    "2.2 GB - Logic game tốt"
    "2.2 GB - IBM, chuyên gọi tool Agent"
    "1.1 GB - Rất nhẹ, gọi tool"
    "1.1 GB - Suy luận ngắn"
    "1.0 GB - Siêu nhẹ đa năng"
    "4.3 GB - Gemma 4 nén, dự phòng"
)
TOTAL=$(( ${#MODELS[@]} - 1 ))

while true; do
    echo -e "\n${CYAN}========== DANH SÁCH ${TOTAL} MODEL ROBLOX (≤4B) ==========${NC}"
    for i in $(seq 1 $TOTAL); do
        printf " %2d) %-22s %s\n" "$i" "${MODELS[$i]}" "${INFO[$i]}"
    done
    echo -e "${YELLOW}L) List  0) Thoát (API vẫn chạy)${NC}"
    read -r -p $'👉 Nhập số (VD: 1 6): ' input || break
    read -r -a choices <<< "$input"
    [ "${#choices[@]}" -eq 0 ] && continue
    case "${choices[0]}" in
        0) break ;;
        L|l) ollama list; continue ;;
    esac

    for idx in "${choices[@]}"; do
        [[ "$idx" =~ ^[0-9]+$ ]] && (( idx>=1 && idx<=TOTAL )) || continue
        m="${MODELS[$idx]}"
        echo -e "${YELLOW}📥 Tải $m...${NC}"
        ollama pull "$m" || continue
        cm=$(ensure_ctx "$m")
        echo -e "${GREEN}✔ Model ID dùng trong Rustudio: ${cm}${NC}"
    done
done
