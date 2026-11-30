#!/usr/bin/env bash
# =========================================================
# GOST v3 mTLS 双向认证代理一键管理脚本  v2.1
#
# 相比旧版修掉的问题：
#   1. 证书检测：旧版只扫三个目录，且 acme.sh 分支有引号 bug（`-f "$d/*.key"` 永不成立）；
#      现在扫平台证书 /etc/vpsmanager/certs/<域名>/、mack-a、certbot、acme.sh 四处，
#      并按「证书 SAN 是否覆盖你要用的域名」来决定能不能用。
#   2. 自签兜底：旧版 `openssl x509 -req` 不带扩展，生成的证书没有 SAN，
#      Chrome/Edge 从 58 版起不认 CN，直接 ERR_CERT_COMMON_NAME_INVALID。
#      现在必带 subjectAltName / basicConstraints / keyUsage / extendedKeyUsage。
#   3. 新增「只换服务端证书」入口，不用整机重装（旧版换域名/换证书只能卸载重装）。
#   4. 新增证书到期自动生效：每天核对一次证书指纹，变了就重启 gost，
#      免得 Let's Encrypt 续期后服务还在用旧证书。
#   5. 安装后自检：打印实际出示的证书（签发者/SAN/到期）并做一次真实的 mTLS 代理请求。
#   6. 卸载默认保留证书文件，避免把已经导入到客户端的 client.p12 弄丢。
#
# 用法：
#   gost            交互菜单
#   gost install    安装/重新配置
#   gost cert       查看当前服务端证书状态
#   gost cert auto  自动挑选与当前域名匹配的证书换上
#   gost cert use <cert> <key> [域名]   指定证书换上
#   gost cert selfsigned [域名]         重新生成自签证书（带 SAN）
#   gost test / info / log / restart / start / stop / uninstall
# =========================================================

set -e

SCRIPT_VERSION="2.1"
DRY_RUN="${GOST_DRY_RUN:-0}"

RED="\033[0;31m"
GREEN="\033[0;32m"
YELLOW="\033[0;33m"
SKYBLUE="\033[0;36m"
GRAY="\033[0;90m"
PLAIN="\033[0m"

CONFIG_DIR="${GOST_CONFIG_DIR:-/etc/gost}"
CERTS_DIR="${GOST_CERTS_DIR:-${CONFIG_DIR}/certs}"
BACKUP_DIR="${CONFIG_DIR}/backups"
CONFIG_FILE="${CONFIG_DIR}/config.yaml"
ENV_FILE="${CONFIG_DIR}/config.env"
SERVICE_FILE="/etc/systemd/system/gost.service"
BIN_PATH="/usr/local/bin/gost-bin"
GLOBAL_LINK="/usr/local/bin/gost"
WATCH_SCRIPT="/usr/local/lib/gost/cert-watch.sh"
WATCH_SERVICE="/etc/systemd/system/gost-cert-watch.service"
WATCH_TIMER="/etc/systemd/system/gost-cert-watch.timer"

# 平台（VPS Manager）签发的证书目录
PLATFORM_CERT_ROOT="/etc/vpsmanager/certs"

CURRENT_SCRIPT="$(readlink -f "$0" 2>/dev/null || echo "$(cd "$(dirname "$0")" && pwd)/$(basename "$0")")"

# ---------------------------------------------------------------- 基础工具

# 交互读入助手：读不到输入时给出明确提示，而不是静默退出
prompt() {
    local msg="$1" var="$2" def="${3:-}" ans=""
    printf '%s' "$msg"
    if ! IFS= read -r ans; then
        echo -e "\n${RED}[错误]${PLAIN} 读取不到输入：当前会话不是交互终端。"
        echo -e "        请在本地 SSH 终端里运行本脚本，或使用非交互命令 gost cert auto / cert use。"
        exit 1
    fi
    if [[ -z "$ans" ]]; then ans="$def"; fi
    printf -v "$var" '%s' "$ans"
}

pause() {
    printf '%s' "按回车键继续..."
    read -r _ || true
}

check_root() {
    if [[ ${EUID} -ne 0 ]]; then
        echo -e "${RED}[错误]${PLAIN} 必须使用 root 权限运行此脚本！"
        exit 1
    fi
}

check_arch() {
    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64) GOST_ARCH="linux_amd64" ;;
        aarch64|arm64) GOST_ARCH="linux_arm64" ;;
        *) echo -e "${RED}[错误]${PLAIN} 暂不支持当前架构: ${arch}"; exit 1 ;;
    esac
}

install_dependencies() {
    echo -e "${SKYBLUE}[信息]${PLAIN} 正在检查并安装必要依赖..."
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -y >/dev/null 2>&1 || true
        apt-get install -y curl wget tar lsof procps openssl ca-certificates jq zip python3 iproute2 >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y curl wget tar lsof procps-ng openssl ca-certificates jq zip python3 iproute >/dev/null 2>&1 || true
    elif command -v yum >/dev/null 2>&1; then
        yum install -y curl wget tar lsof procps-ng openssl ca-certificates jq zip python3 iproute >/dev/null 2>&1 || true
    fi
}

is_installed() {
    [[ -f "${BIN_PATH}" && -f "${ENV_FILE}" && -f "${CONFIG_FILE}" ]]
}

# 0 = 被占用，1 = 空闲
is_port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -lntH 2>/dev/null | awk -v p=":${port}" '$4 ~ p"$"' | grep -q . && return 0 || return 1
    elif command -v lsof >/dev/null 2>&1; then
        lsof -iTCP:"${port}" -sTCP:LISTEN -P -n >/dev/null 2>&1 && return 0 || return 1
    else
        (echo >/dev/tcp/127.0.0.1/"${port}") >/dev/null 2>&1 && return 0 || return 1
    fi
}

get_random_high_port() {
    local candidate_port
    local blacklist_regex="^(10080|10086|10808|10809|11211|20000|2053|2083|2087|2096|27017|33060|54321)$"
    while true; do
        if command -v shuf >/dev/null 2>&1; then
            candidate_port=$(shuf -i 10000-60000 -n 1)
        else
            candidate_port=$(( RANDOM % 50001 + 10000 ))
        fi
        if [[ "$candidate_port" =~ $blacklist_regex ]]; then continue; fi
        if is_port_in_use "${candidate_port}"; then continue; fi
        echo "${candidate_port}"
        return 0
    done
}

get_public_ip() {
    local ip
    ip=$(curl -s4m 4 https://api.ipify.org || curl -s4m 4 https://ip.sb || curl -s4m 4 https://ifconfig.me || echo "127.0.0.1")
    echo "$ip"
}

get_latest_version() {
    local tag
    tag=$(curl -s https://api.github.com/repos/go-gost/gost/releases/latest | jq -r .tag_name 2>/dev/null || echo "")
    if [[ -z "$tag" || "$tag" == "null" ]]; then
        tag="v3.3.0"
    fi
    echo "$tag"
}

install_gost_bin() {
    if [[ -f "${BIN_PATH}" && -x "${BIN_PATH}" ]]; then
        echo -e "${GREEN}[信息]${PLAIN} GOST 已存在: $(${BIN_PATH} -V 2>/dev/null | head -1)"
        return 0
    fi
    check_arch
    local tag version_num tar_file download_url temp_dir
    tag=$(get_latest_version)
    version_num="${tag#v}"
    tar_file="gost_${version_num}_${GOST_ARCH}.tar.gz"
    download_url="https://github.com/go-gost/gost/releases/download/${tag}/${tar_file}"

    echo -e "${SKYBLUE}[信息]${PLAIN} 正在从 GitHub 下载 GOST v3 (${tag})..."
    temp_dir=$(mktemp -d)
    cd "${temp_dir}"

    if ! wget --no-check-certificate -q -O gost.tar.gz "${download_url}"; then
        echo -e "${YELLOW}[提示]${PLAIN} 直连下载失败，尝试使用加速代理..."
        wget --no-check-certificate -q -O gost.tar.gz "https://ghproxy.net/${download_url}" || {
            echo -e "${RED}[错误]${PLAIN} GOST 二进制包下载失败，请检查网络！"
            rm -rf "${temp_dir}"
            exit 1
        }
    fi

    tar -zxf gost.tar.gz
    if [[ ! -f "gost" ]]; then
        echo -e "${RED}[错误]${PLAIN} 解压失败，未找到 gost 二进制！"
        rm -rf "${temp_dir}"
        exit 1
    fi
    chmod +x gost
    mv gost "${BIN_PATH}"
    rm -rf "${temp_dir}"
    echo -e "${GREEN}[成功]${PLAIN} GOST 安装完成: $(${BIN_PATH} -V 2>/dev/null | head -1)"
}

# ---------------------------------------------------------------- 证书识别

# 取证书的 SAN 域名列表（一行一个）
cert_san_dns() {
    local cert="$1"
    openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null \
        | tr ',' '\n' | sed -n 's/.*DNS:\([^ ,]*\).*/\1/p' | tr -d ' '
}

cert_san_ip() {
    local cert="$1"
    openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null \
        | tr ',' '\n' | sed -n 's/.*IP Address:\([^ ,]*\).*/\1/p' | tr -d ' '
}

cert_cn() {
    local cert="$1"
    openssl x509 -in "$cert" -noout -subject 2>/dev/null \
        | sed -n 's/.*CN[ =]*//p' | awk '{print $1}' | tr -d '/'
}

# 证书里最主要的身份（第一个 SAN 域名 / SAN IP / CN）
cert_primary_name() {
    local cert="$1" n
    n=$(cert_san_dns "$cert" | head -n 1)
    if [[ -z "$n" ]]; then n=$(cert_san_ip "$cert" | head -n 1); fi
    if [[ -z "$n" ]]; then n=$(cert_cn "$cert"); fi
    echo "$n"
}

# 证书是否覆盖某个域名（只认 SAN；无 SAN 的证书一律判为不覆盖）
cert_covers() {
    local cert="$1" name="$2" d wildcard
    if [[ -z "$name" ]]; then return 1; fi
    while IFS= read -r d; do
        if [[ "$d" == "$name" ]]; then return 0; fi
        # 通配符证书 *.example.com 覆盖 a.example.com
        if [[ "$d" == \*.* ]]; then
            wildcard="${d#\*}"
            if [[ "$name" == *"$wildcard" ]]; then return 0; fi
        fi
    done < <(cert_san_dns "$cert")
    while IFS= read -r d; do
        if [[ "$d" == "$name" ]]; then return 0; fi
    done < <(cert_san_ip "$cert")
    return 1
}

cert_has_san() {
    openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null | grep -q "subjectAltName" 2>/dev/null
}

# 扫描本机所有可用证书，输出 4 列：域名<TAB>证书<TAB>私钥<TAB>来源
discover_certs() {
    local d f base key
    # 1) 平台签发（Let's Encrypt，面板自动续期，优先级最高）
    if [[ -d "${PLATFORM_CERT_ROOT}" ]]; then
        for d in "${PLATFORM_CERT_ROOT}"/*/; do
            [[ -f "${d}fullchain.pem" && -f "${d}privkey.pem" ]] || continue
            printf '%s\t%s\t%s\t%s\n' "$(cert_primary_name "${d}fullchain.pem")" "${d}fullchain.pem" "${d}privkey.pem" "平台(LE)"
        done
    fi
    # 2) mack-a / v2ray-agent
    for f in /etc/v2ray-agent/tls/*.crt; do
        [[ -f "$f" ]] || continue
        base="${f%.crt}"
        key="${base}.key"
        [[ -f "$key" ]] || continue
        printf '%s\t%s\t%s\t%s\n' "$(cert_primary_name "$f")" "$f" "$key" "mack-a"
    done
    # 3) certbot
    for d in /etc/letsencrypt/live/*/; do
        [[ -f "${d}fullchain.pem" && -f "${d}privkey.pem" ]] || continue
        printf '%s\t%s\t%s\t%s\n' "$(cert_primary_name "${d}fullchain.pem")" "${d}fullchain.pem" "${d}privkey.pem" "certbot"
    done
    # 4) acme.sh（旧版这里的 -f "$d/*.key" 因为加了引号永远为假，等于从没生效过）
    for d in /root/.acme.sh/*/; do
        [[ -f "${d}fullchain.cer" ]] || continue
        key=$(ls "${d}"*.key 2>/dev/null | head -n 1)
        [[ -f "$key" ]] || continue
        printf '%s\t%s\t%s\t%s\n' "$(cert_primary_name "${d}fullchain.cer")" "${d}fullchain.cer" "$key" "acme.sh"
    done
}

print_cert_table() {
    local found=0 name cert key src
    echo -e "${SKYBLUE}本机现有证书：${PLAIN}"
    while IFS=$'\t' read -r name cert key src; do
        if [[ -z "$cert" ]]; then continue; fi
        found=1
        printf '  %-12s %-34s %s\n' "[$src]" "${name:-<无SAN>}" "$(dirname "$cert")"
    done < <(discover_certs)
    if [[ $found -eq 0 ]]; then
        echo -e "  ${GRAY}（没有找到任何可复用证书）${PLAIN}"
    fi
}

# 按域名挑一张能覆盖它的证书，输出 证书<TAB>私钥<TAB>来源
pick_cert_for() {
    local domain="$1" name cert key src
    while IFS=$'\t' read -r name cert key src; do
        if [[ -z "$cert" ]]; then continue; fi
        if cert_covers "$cert" "$domain"; then
            printf '%s\t%s\t%s\n' "$cert" "$key" "$src"
            return 0
        fi
    done < <(discover_certs)
    return 1
}

describe_cert() {
    local cert="$1"
    [[ -f "$cert" ]] || { echo "  (文件不存在: $cert)"; return 1; }
    echo "  证书  : $cert"
    echo "  主题  : $(openssl x509 -in "$cert" -noout -subject 2>/dev/null | sed 's/^subject=//')"
    echo "  签发者: $(openssl x509 -in "$cert" -noout -issuer 2>/dev/null | sed 's/^issuer=//')"
    local san
    san=$(cert_san_dns "$cert" | paste -sd, -)
    if [[ -z "$san" ]]; then san='<无 SAN — 浏览器会拒绝>'; fi
    echo "  SAN   : $san"
    echo "  到期  : $(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')"
}

# ---------------------------------------------------------------- 证书生成

ensure_ca() {
    mkdir -p "${CERTS_DIR}"
    if [[ -f "${CERTS_DIR}/ca.crt" && -f "${CERTS_DIR}/ca.key" ]]; then
        return 0
    fi
    echo -e "${SKYBLUE}[信息]${PLAIN} 生成 mTLS 根证书 (CA，10 年)..."
    cd "${CERTS_DIR}"
    openssl genrsa -out ca.key 2048 >/dev/null 2>&1
    openssl req -x509 -new -nodes -key ca.key -sha256 -days 3650 -out ca.crt \
        -subj "/C=CN/ST=State/L=City/O=GOST-mTLS-CA/CN=GOST-mTLS-Root-CA" >/dev/null 2>&1
    chmod 600 ca.key
}

# 服务端证书的扩展：旧版缺的就是这一块
_write_server_ext() {
    local name="$1" out="$2"
    {
        echo "basicConstraints = critical,CA:FALSE"
        echo "keyUsage = critical,digitalSignature,keyEncipherment"
        echo "extendedKeyUsage = serverAuth"
        echo "subjectKeyIdentifier = hash"
        echo "authorityKeyIdentifier = keyid,issuer"
        if [[ "$name" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
            echo "subjectAltName = IP:${name}"
        else
            echo "subjectAltName = DNS:${name}"
        fi
    } > "$out"
}

_write_client_ext() {
    cat > "$1" <<'EOF'
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = clientAuth
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid,issuer
subjectAltName = DNS:gost-client
EOF
}

gen_selfsigned() {
    local domain="$1"
    mkdir -p "${CERTS_DIR}"
    ensure_ca
    cd "${CERTS_DIR}"
    echo -e "${SKYBLUE}[信息]${PLAIN} 为 ${domain} 生成带 SAN 的自签服务端证书..."
    _write_server_ext "$domain" server.ext
    openssl genrsa -out server.key 2048 >/dev/null 2>&1
    openssl req -new -key server.key -out server.csr -subj "/C=CN/ST=State/L=City/O=GOST-Server/CN=${domain}" >/dev/null 2>&1
    openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
        -out server.crt -days 3650 -sha256 -extfile server.ext >/dev/null 2>&1
    chmod 600 server.key
    rm -f server.csr
    echo -e "${GREEN}[成功]${PLAIN} 自签证书已生成（含 SAN）"
    describe_cert "${CERTS_DIR}/server.crt"
}

gen_client_cert() {
    local p12_pass="$1"
    mkdir -p "${CERTS_DIR}"
    ensure_ca
    cd "${CERTS_DIR}"
    echo -e "${SKYBLUE}[信息]${PLAIN} 生成客户端证书 (mTLS)..."
    _write_client_ext client.ext
    openssl genrsa -out client.key 2048 >/dev/null 2>&1
    openssl req -new -key client.key -out client.csr -subj "/C=CN/ST=State/L=City/O=GOST-Client/CN=gost-client" >/dev/null 2>&1
    openssl x509 -req -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
        -out client.crt -days 3650 -sha256 -extfile client.ext >/dev/null 2>&1
    chmod 600 client.key
    rm -f client.csr

    # Windows / macOS / iOS / 安卓通用 p12，带友好名
    openssl pkcs12 -export -out client.p12 -inkey client.key -in client.crt \
        -certfile ca.crt -name "GOST mTLS Client" -passout "pass:${p12_pass}" >/dev/null 2>&1
    chmod 600 client.p12

    # 兼容老 Windows（XP/2003 之外一般用不到），失败不影响主流程
    openssl pkcs12 -export -legacy -out client-legacy.p12 -inkey client.key -in client.crt \
        -certfile ca.crt -name "GOST mTLS Client" -passout "pass:${p12_pass}" >/dev/null 2>&1 || rm -f client-legacy.p12

    rm -f client-certs.zip client-certs.tar.gz
    local files=(ca.crt client.crt client.key client.p12)
    if [[ -f client-legacy.p12 ]]; then files+=(client-legacy.p12); fi
    zip -q -j client-certs.zip "${files[@]}" 2>/dev/null || true
    tar -zcf client-certs.tar.gz "${files[@]}" 2>/dev/null || true
    echo -e "${GREEN}[成功]${PLAIN} 客户端证书已生成: ${CERTS_DIR}/client.p12"
}

# ---------------------------------------------------------------- 配置与服务

write_config() {
    local port="$1" server_cert="$2" server_key="$3" domain="$4" p12_pass="$5" cert_source="$6"

    mkdir -p "${CONFIG_DIR}"
    cat > "${CONFIG_FILE}" <<EOF
services:
  - name: gost-mtls-proxy
    addr: ":${port}"
    handler:
      type: http
    listener:
      type: tls
      tls:
        certFile: "${server_cert}"
        keyFile: "${server_key}"
        caFile: "${CERTS_DIR}/ca.crt"
EOF
    cat > "${ENV_FILE}" <<EOF
PORT="${port}"
SERVER_CERT="${server_cert}"
SERVER_KEY="${server_key}"
CA_CERT="${CERTS_DIR}/ca.crt"
DOMAIN="${domain}"
P12_PASS="${p12_pass}"
CERT_SOURCE="${cert_source}"
EOF
    chmod 600 "${ENV_FILE}"
}

setup_systemd() {
    if [[ "$DRY_RUN" == "1" ]]; then
        echo -e "${GRAY}[dry-run] 跳过 systemd 单元写入与服务重启${PLAIN}"
        return 0
    fi
    local ssl_reload=""
    # gost 不监听证书文件变化，续期后必须重启；这里交给 cert-watch 定时器判断
    cat > "${SERVICE_FILE}" <<EOF
[Unit]
Description=GOST v3 mTLS Proxy Service
After=network.target network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=${BIN_PATH} -C ${CONFIG_FILE}
Restart=always
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

    mkdir -p "$(dirname "${WATCH_SCRIPT}")"
    cat > "${WATCH_SCRIPT}" <<'EOF'
#!/usr/bin/env bash
# 证书变了就重启 gost（Let's Encrypt 续期后不用手动处理）
set -e
ENV_FILE="/etc/gost/config.env"
[[ -f "$ENV_FILE" ]] || exit 0
# shellcheck disable=SC1090
. "$ENV_FILE"
[[ -f "$SERVER_CERT" && -f "$SERVER_KEY" ]] || exit 0
sum=$(cat "$SERVER_CERT" "$SERVER_KEY" | sha256sum | awk '{print $1}')
state="/etc/gost/cert.sha256"
old=""
if [[ -f "$state" ]]; then old=$(cat "$state"); fi
echo "$sum" > "$state"
if [[ -n "$old" && "$old" != "$sum" ]]; then
    systemctl restart gost.service || true
    logger -t gost-cert-watch "服务端证书已变化，已重启 gost.service" || true
fi
EOF
    chmod +x "${WATCH_SCRIPT}"

    cat > "${WATCH_SERVICE}" <<EOF
[Unit]
Description=Check gost server certificate and reload if changed

[Service]
Type=oneshot
ExecStart=${WATCH_SCRIPT}
EOF

    cat > "${WATCH_TIMER}" <<'EOF'
[Unit]
Description=Daily gost certificate change check

[Timer]
OnBootSec=5min
OnUnitActiveSec=1d
RandomizedDelaySec=10min
Persistent=true

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable gost.service >/dev/null 2>&1
    systemctl restart gost.service
    systemctl enable --now gost-cert-watch.timer >/dev/null 2>&1 || true
    sleep 1
    # 记录初始指纹，避免第一次跑起来就误重启
    if [[ -f "${ENV_FILE}" ]]; then
        . "${ENV_FILE}"
        if [[ -f "${SERVER_CERT}" && -f "${SERVER_KEY}" ]]; then
            cat "${SERVER_CERT}" "${SERVER_KEY}" | sha256sum | awk '{print $1}' > "${CONFIG_DIR}/cert.sha256"
        fi
    fi
}

backup_config() {
    mkdir -p "${BACKUP_DIR}"
    local ts
    ts=$(date +%Y%m%d-%H%M%S)
    local dst="${BACKUP_DIR}/${ts}"
    mkdir -p "$dst"
    [[ -f "${CONFIG_FILE}" ]] && cp -a "${CONFIG_FILE}" "$dst"/ 2>/dev/null || true
    [[ -f "${ENV_FILE}" ]] && cp -a "${ENV_FILE}" "$dst"/ 2>/dev/null || true
    echo "${dst}"
}

# 只换服务端证书：不碰端口、不碰客户端证书
apply_server_cert() {
    local cert="$1" key="$2" domain="$3" source="$4"
    local port="${PORT:-27963}" p12_pass="${P12_PASS:-123456}"

    [[ -f "$cert" ]] || { echo -e "${RED}[错误]${PLAIN} 证书不存在: $cert"; return 1; }
    [[ -f "$key" ]]  || { echo -e "${RED}[错误]${PLAIN} 私钥不存在: $key"; return 1; }

    # 私钥与证书是否配对
    local a b
    a=$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null | openssl sha256)
    b=$(openssl pkey -in "$key" -pubout 2>/dev/null | openssl sha256)
    if [[ "$a" != "$b" ]]; then
        echo -e "${RED}[错误]${PLAIN} 私钥与证书不匹配，拒绝应用。"
        return 1
    fi

    if ! cert_has_san "$cert"; then
        echo -e "${YELLOW}[警告]${PLAIN} 这张证书没有 SAN，Chrome/Edge 会直接拒绝（CN 已不被认）。"
        prompt "仍然使用？[y/N]: " force
        if [[ "$force" != "y" && "$force" != "Y" ]]; then return 1; fi
    fi
    if ! cert_covers "$cert" "$domain"; then
        echo -e "${YELLOW}[警告]${PLAIN} 证书 SAN 不包含 ${domain}，浏览器访问会报 ERR_CERT_COMMON_NAME_INVALID。"
        echo -e "        证书 SAN: $(cert_san_dns "$cert" | paste -sd, -)"
        prompt "仍然使用？[y/N]: " force
        if [[ "$force" != "y" && "$force" != "Y" ]]; then return 1; fi
    fi

    local bk
    bk=$(backup_config)
    echo -e "${GRAY}[备份] ${bk}${PLAIN}"

    write_config "$port" "$cert" "$key" "$domain" "$p12_pass" "$source"
    describe_cert "$cert"
    if [[ "$DRY_RUN" == "1" ]]; then
        echo -e "${GRAY}[dry-run] 配置已写入 ${CONFIG_FILE}，未重启服务${PLAIN}"
        return 0
    fi
    systemctl restart gost.service
    sleep 2
    if systemctl is-active --quiet gost.service; then
        echo -e "${GREEN}[成功]${PLAIN} gost 已用新证书重启"
    else
        echo -e "${RED}[错误]${PLAIN} gost 启动失败，日志："
        journalctl -u gost.service -n 15 --no-pager
        return 1
    fi
    cat "${cert}" "${key}" | sha256sum | awk '{print $1}' > "${CONFIG_DIR}/cert.sha256" 2>/dev/null || true
}

# 安装后自检：看实际出示的证书 + 真实跑一次 mTLS 代理
verify_deployment() {
    [[ -f "${ENV_FILE}" ]] || return 0
    if [[ "$DRY_RUN" == "1" ]]; then echo -e "${GRAY}[dry-run] 跳过在线自检${PLAIN}"; return 0; fi
    # shellcheck disable=SC1090
    . "${ENV_FILE}"
    local target="${DOMAIN:-127.0.0.1}"
    local sni_host="$target"
    # 域名解析到本机时直接连本地，避免 NAT/回环差异
    echo -e ""
    echo -e "${SKYBLUE}[自检] 服务器实际出示的证书：${PLAIN}"
    local line
    line=$(echo | timeout 8 openssl s_client -connect 127.0.0.1:"${PORT}" -servername "${sni_host}" 2>/dev/null \
        | openssl x509 -noout -subject -issuer -enddate -ext subjectAltName 2>/dev/null) || true
    if [[ -n "$line" ]]; then
        echo "$line" | sed 's/^/  /'
    else
        echo -e "  ${RED}拿不到证书，服务可能没起来${PLAIN}"
    fi
}

test_proxy() {
    if [[ ! -f "${ENV_FILE}" ]]; then
        echo -e "${RED}[错误]${PLAIN} 未找到配置文件，请先安装 GOST！"
        return 1
    fi
    # shellcheck disable=SC1090
    . "${ENV_FILE}"
    local host="${DOMAIN:-127.0.0.1}"
    local resolve_arg=()
    if [[ "$host" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        resolve_arg=()
    else
        resolve_arg=(--resolve "${host}:${PORT}:127.0.0.1")
    fi

    echo -e "${SKYBLUE}[测试 1] 合法客户端证书 (mTLS) 本地连通...${PLAIN}"
    local res
    res=$(curl -s4m 8 "${resolve_arg[@]}" \
        --proxy-cert "${CERTS_DIR}/client.crt" \
        --proxy-key "${CERTS_DIR}/client.key" \
        -x "https://${host}:${PORT}" https://api.ipify.org 2>/dev/null || echo "")
    if [[ -n "$res" ]]; then
        echo -e "${GREEN}[成功] mTLS 代理握手成功，出口 IP: ${res}${PLAIN}"
    else
        echo -e "${RED}[失败] mTLS 代理连接失败，请检查服务状态与证书。${PLAIN}"
    fi

    echo -e "${SKYBLUE}[测试 2] 无证书探测（预期被 TLS 层拒绝）...${PLAIN}"
    local probe
    probe=$(curl -4s -o /dev/null -w "%{http_code}" -m 5 "${resolve_arg[@]}" \
        -x "https://${host}:${PORT}" https://api.ipify.org 2>&1 || true)
    if [[ "$probe" == "000" ]]; then
        echo -e "${GREEN}[成功] 无客户端证书被拒绝，抗主动探测正常。${PLAIN}"
    else
        echo -e "${YELLOW}[提示] 无证书请求返回: ${probe}（若为 000 之外的数字说明没真正要求证书）${PLAIN}"
    fi

    # 真实公网回环（域名能解析到本机时才做，避免误判）
    if [[ "$host" != "127.0.0.1" && ! "$host" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        echo -e "${SKYBLUE}[测试 3] 通过公网域名 ${host}:${PORT} 完整验证（含证书链信任）...${PLAIN}"
        local pub
        pub=$(curl -s4m 10 --proxy-cert "${CERTS_DIR}/client.crt" --proxy-key "${CERTS_DIR}/client.key" \
            -x "https://${host}:${PORT}" https://api.ipify.org 2>/dev/null || echo "")
        if [[ -n "$pub" ]]; then
            echo -e "${GREEN}[成功] 公网链路 + 证书链校验通过，出口 IP: ${pub}${PLAIN}"
        else
            echo -e "${YELLOW}[提示] 公网域名直连失败（可能 DNS 未指向本机或防火墙未放行该端口），这不影响本地自检结果。${PLAIN}"
        fi
    fi
}

# ---------------------------------------------------------------- 证书下载

start_download_server() {
    if [[ ! -f "${CERTS_DIR}/client.p12" ]]; then
        echo -e "${RED}[错误]${PLAIN} 未找到客户端证书，请先安装 GOST mTLS 服务！"
        return 1
    fi
    # shellcheck disable=SC1090
    . "${ENV_FILE}" 2>/dev/null || true
    local server_ip token dl_port
    server_ip=$(get_public_ip)
    token=$(openssl rand -hex 6)
    dl_port=$(get_random_high_port)

    local cert_for_dl="${SERVER_CERT}" key_for_dl="${SERVER_KEY}"
    if [[ ! -f "${cert_for_dl}" || ! -f "${key_for_dl}" ]]; then
        cert_for_dl="${CERTS_DIR}/server.crt"
        key_for_dl="${CERTS_DIR}/server.key"
    fi
    if [[ ! -f "${cert_for_dl}" || ! -f "${key_for_dl}" ]]; then
        echo -e "${RED}[错误]${PLAIN} 服务端证书缺失，无法开启 HTTPS 下载。"
        return 1
    fi

    local dl_dir="/tmp/gost_download_${token}"
    mkdir -p "${dl_dir}/${token}"
    cp "${CERTS_DIR}/client.p12" "${dl_dir}/${token}/client.p12"
    if [[ -f "${CERTS_DIR}/client-certs.zip" ]]; then
        cp "${CERTS_DIR}/client-certs.zip" "${dl_dir}/${token}/client-certs.zip"
    fi
    cp "${CERTS_DIR}/ca.crt" "${dl_dir}/${token}/ca.crt"

    cat > "${dl_dir}/https_server.py" <<'PYEOF'
import http.server, ssl, sys, os
port, web_dir, cert_file, key_file = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
os.chdir(web_dir)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(certfile=cert_file, keyfile=key_file)
httpd = http.server.HTTPServer(('0.0.0.0', port), http.server.SimpleHTTPRequestHandler)
httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
try:
    httpd.serve_forever()
except Exception:
    pass
PYEOF

    python3 "${dl_dir}/https_server.py" "${dl_port}" "${dl_dir}" "${cert_for_dl}" "${key_for_dl}" >/dev/null 2>&1 &
    local server_pid=$!

    clear
    echo -e "${GREEN}====================================================${PLAIN}"
    echo -e "${GREEN}      GOST mTLS 客户端证书临时下载服务 (HTTPS)${PLAIN}"
    echo -e "${GREEN}====================================================${PLAIN}"
    echo -e "  ${SKYBLUE}安全下载链接（3 分钟有效）：${PLAIN}"
    echo -e ""
    if [[ -n "${DOMAIN}" && "${DOMAIN}" != "${server_ip}" ]]; then
        echo -e "  🔒 PKCS#12 证书（域名）:"
        echo -e "     ${GREEN}https://${DOMAIN}:${dl_port}/${token}/client.p12${PLAIN}"
        if [[ -f "${CERTS_DIR}/client-certs.zip" ]]; then
            echo -e "  🔒 完整证书包（域名）:"
            echo -e "     ${GREEN}https://${DOMAIN}:${dl_port}/${token}/client-certs.zip${PLAIN}"
        fi
        echo -e ""
    fi
    echo -e "  🔒 PKCS#12 证书（IP 直连）:"
    echo -e "     ${GREEN}https://${server_ip}:${dl_port}/${token}/client.p12${PLAIN}"
    if [[ -f "${CERTS_DIR}/client-certs.zip" ]]; then
        echo -e "  🔒 完整证书包（IP 直连）:"
        echo -e "     ${GREEN}https://${server_ip}:${dl_port}/${token}/client-certs.zip${PLAIN}"
    fi
    echo -e ""
    echo -e "  🔑 证书导入密码: ${SKYBLUE}${P12_PASS:-123456}${PLAIN}"
    echo -e "${GREEN}====================================================${PLAIN}"
    echo -e "  ${YELLOW}证书是公信证书时，浏览器不会提示不受信任；只有 mTLS 会弹一次选择证书。${PLAIN}"
    echo -e "  ${YELLOW}3 分钟后自动销毁，按 [q] 提前退出。${PLAIN}"
    echo -e "${GREEN}====================================================${PLAIN}"

    local remaining=180
    while [[ $remaining -gt 0 ]]; do
        printf "\r  ⏳ 剩余有效时间: %02d:%02d (按 [q] 提前退出)... " $((remaining / 60)) $((remaining % 60))
        if read -r -t 1 -n 1 user_input 2>/dev/null; then
            if [[ "$user_input" == "q" || "$user_input" == "Q" ]]; then echo ""; break; fi
        fi
        if ! kill -0 "${server_pid}" 2>/dev/null; then
            echo -e "\n${RED}[提示] 下载服务进程已结束${PLAIN}"
            break
        fi
        remaining=$((remaining - 1))
    done
    echo ""
    kill "${server_pid}" >/dev/null 2>&1 || true
    rm -rf "${dl_dir}"
    echo -e "${GREEN}[已安全关闭] 临时端口与文件已清理。${PLAIN}"
    sleep 1
}

# ---------------------------------------------------------------- 展示

show_proxy_info() {
    if [[ ! -f "${ENV_FILE}" ]]; then
        echo -e "${RED}[错误]${PLAIN} 未检测到已保存的配置信息！"
        return 1
    fi
    # shellcheck disable=SC1090
    . "${ENV_FILE}"
    local server_ip host_str
    server_ip=$(get_public_ip)
    host_str="${DOMAIN:-$server_ip}"

    echo -e ""
    echo -e "${GREEN}======================================================${PLAIN}"
    echo -e "${GREEN}            GOST v3 mTLS 代理连接信息${PLAIN}"
    echo -e "${GREEN}======================================================${PLAIN}"
    echo -e "  ${SKYBLUE}服务器地址 :${PLAIN} ${host_str} (${server_ip})"
    echo -e "  ${SKYBLUE}监听端口   :${PLAIN} ${PORT}"
    echo -e "  ${SKYBLUE}认证模式   :${PLAIN} ${GREEN}mTLS (双向 TLS，免密码)${PLAIN}"
    echo -e "  ${SKYBLUE}证书来源   :${PLAIN} ${CERT_SOURCE:-未知}"
    echo -e "  ${SKYBLUE}服务端证书 :${PLAIN} ${SERVER_CERT}"
    echo -e "  ${SKYBLUE}客户端证书 :${PLAIN} ${CERTS_DIR}/client.p12"
    echo -e "  ${SKYBLUE}导入密码   :${PLAIN} ${P12_PASS:-123456}"
    echo -e "${GREEN}======================================================${PLAIN}"
    echo -e "  ${SKYBLUE}ZeroOmega / 浏览器配置：${PLAIN}"
    echo -e "    - 协议: ${GREEN}HTTPS${PLAIN}"
    echo -e "    - 服务器: ${GREEN}${host_str}${PLAIN}"
    echo -e "    - 端口: ${GREEN}${PORT}${PLAIN}"
    echo -e "    - 用户名/密码: ${YELLOW}留空${PLAIN}"
    echo -e "  ${SKYBLUE}Windows 客户端：${PLAIN}"
    echo -e "    1. 双击 client.p12 → 导入到「当前用户 → 个人」存储（必须含私钥）"
    echo -e "    2. 若服务端是自签证书，还需把 ca.crt 导入「受信任的根证书颁发机构」"
    echo -e "    3. ${YELLOW}完全退出并重开 Chrome${PLAIN}；连代理时按提示选 gost-client 证书"
    echo -e "${GREEN}======================================================${PLAIN}"
    echo -e "  ${SKYBLUE}命令行自测：${PLAIN}"
    echo -e "  curl --proxy-cert ${CERTS_DIR}/client.crt --proxy-key ${CERTS_DIR}/client.key \\\\"
    echo -e "       -x https://${host_str}:${PORT} https://api.ipify.org"
    echo -e "${GREEN}======================================================${PLAIN}"
    echo -e ""
}

get_status() {
    if ! is_installed; then
        echo -e "${YELLOW}○ 未安装${PLAIN}"
    elif systemctl is-active --quiet gost.service; then
        echo -e "${GREEN}● 运行中${PLAIN}"
    else
        echo -e "${RED}○ 已停止${PLAIN}"
    fi
}

show_cert_status() {
    if [[ ! -f "${ENV_FILE}" ]]; then
        echo -e "${RED}[错误]${PLAIN} 尚未安装。"
        return 1
    fi
    # shellcheck disable=SC1090
    . "${ENV_FILE}"
    echo -e "${SKYBLUE}当前配置：${PLAIN} 域名 ${DOMAIN} / 端口 ${PORT} / 来源 ${CERT_SOURCE:-未知}"
    describe_cert "${SERVER_CERT}"
    if cert_covers "${SERVER_CERT}" "${DOMAIN}"; then
        echo -e "  ${GREEN}✔ 证书覆盖当前域名${PLAIN}"
    else
        echo -e "  ${RED}✘ 证书不覆盖当前域名（浏览器会拒绝）${PLAIN}"
    fi
    echo ""
    print_cert_table
}

# ---------------------------------------------------------------- 安装

interactive_install() {
    echo -e ""
    echo -e "${SKYBLUE}====================================================${PLAIN}"
    echo -e "${SKYBLUE}      GOST v3 mTLS 双向认证代理部署向导 (v${SCRIPT_VERSION})${PLAIN}"
    echo -e "${SKYBLUE}====================================================${PLAIN}"

    if is_installed; then
        # shellcheck disable=SC1090
        . "${ENV_FILE}" 2>/dev/null || true
        echo -e "${YELLOW}[注意] 已安装过：域名 ${DOMAIN} / 端口 ${PORT}${PLAIN}"
        echo -e "${GRAY}  只换证书请不要选这里，回主菜单选 2，不会动客户端证书与端口。${PLAIN}"
        prompt "是否覆盖重新安装？[y/N]: " confirm_reinstall
        if [[ "$confirm_reinstall" != "y" && "$confirm_reinstall" != "Y" ]]; then
            echo -e "${SKYBLUE}[提示] 已取消。${PLAIN}"
            sleep 1
            return 0
        fi
    fi

    echo -e "${SKYBLUE}[1/5] 检查依赖...${PLAIN}"
    install_dependencies

    print_cert_table
    echo ""

    # 先问域名，再按域名挑证书（旧版顺序相反，才会出现“域名填新的、证书还是旧的”）
    local default_domain
    default_domain=$(discover_certs 2>/dev/null | head -n 1 | cut -f1 || true)
    if [[ -z "$default_domain" ]]; then default_domain=$(get_public_ip); fi
    prompt "服务端连接域名或 IP [默认: ${default_domain}]: " input_domain
    local domain="${input_domain:-$default_domain}"

    local server_cert="" server_key="" cert_source="selfsigned"
    local pick
    if pick=$(pick_cert_for "$domain"); then
        server_cert=$(echo "$pick" | cut -f1)
        server_key=$(echo "$pick" | cut -f2)
        cert_source=$(echo "$pick" | cut -f3)
        echo -e "${GREEN}[匹配] 找到覆盖 ${domain} 的证书（来源: ${cert_source}）${PLAIN}"
        describe_cert "$server_cert"
        local use_exist
        prompt "使用这张证书？[Y/n]: " use_exist
        if [[ "$use_exist" == "n" || "$use_exist" == "N" ]]; then
            server_cert=""
            server_key=""
            cert_source="selfsigned"
        fi
    else
        echo -e "${YELLOW}[提示] 本机没有覆盖 ${domain} 的现成证书（只看 SAN，不看 CN）。${PLAIN}"
        echo -e "       将生成自签证书：浏览器需要额外导入 ca.crt 才不报错。"
        echo -e "       若该域名已有平台签发的证书，请先在面板申请，再回来重装。"
    fi

    local default_port
    default_port=$(get_random_high_port)
    local port=""
    while true; do
        prompt "代理监听端口 [默认随机高位: ${default_port}]: " input_port
        port="${input_port:-$default_port}"
        if ! [[ "$port" =~ ^[0-9]+$ ]] || [[ "$port" -lt 1 || "$port" -gt 65535 ]]; then
            echo -e "${RED}[错误]${PLAIN} 端口无效，请输入 1-65535。"
            continue
        fi
        if is_port_in_use "${port}"; then
            echo -e "${RED}[冲突]${PLAIN} 端口 ${port} 已被占用，请换一个。"
            default_port=$(get_random_high_port)
        else
            echo -e "${GREEN}[可用]${PLAIN} 端口 ${port} 可用。"
            break
        fi
    done

    local default_pass="123456"
    prompt "客户端证书 (.p12) 导入密码 [默认: ${default_pass}]: " input_pass
    local p12_pass="${input_pass:-$default_pass}"

    echo -e ""
    echo -e "${SKYBLUE}[2/5] 部署 GOST 核心...${PLAIN}"
    install_gost_bin

    echo -e "${SKYBLUE}[3/5] 准备 mTLS 根证书与客户端证书...${PLAIN}"
    ensure_ca
    if [[ -z "$server_cert" ]]; then
        gen_selfsigned "$domain"
        server_cert="${CERTS_DIR}/server.crt"
        server_key="${CERTS_DIR}/server.key"
        cert_source="selfsigned"
    fi
    gen_client_cert "$p12_pass"

    echo -e "${SKYBLUE}[4/5] 写入配置...${PLAIN}"
    write_config "$port" "$server_cert" "$server_key" "$domain" "$p12_pass" "$cert_source"

    echo -e "${SKYBLUE}[5/5] 启动服务并配置自启/续期自动生效...${PLAIN}"
    setup_systemd
    ln -sf "${CURRENT_SCRIPT}" "${GLOBAL_LINK}" 2>/dev/null || true

    echo -e "${GREEN}[完成] 部署成功${PLAIN}"
    show_proxy_info
    verify_deployment
    test_proxy

    echo -e ""
    prompt "现在开启临时下载链接以取客户端证书？[Y/n]: " open_dl
    if [[ "$open_dl" != "n" && "$open_dl" != "N" ]]; then
        start_download_server
    fi
}

change_server_cert() {
    if ! is_installed; then
        echo -e "${RED}[错误]${PLAIN} 尚未安装 GOST。"
        sleep 2
        return 1
    fi
    # shellcheck disable=SC1090
    . "${ENV_FILE}"
    echo -e "${SKYBLUE}当前：域名 ${DOMAIN} / 端口 ${PORT} / 证书 ${SERVER_CERT}${PLAIN}"
    echo ""
    print_cert_table
    echo ""
    echo -e "  ${GREEN}1)${PLAIN} 自动匹配（推荐，按当前域名挑证书）"
    echo -e "  ${GREEN}2)${PLAIN} 手动指定证书与私钥路径"
    echo -e "  ${GREEN}3)${PLAIN} 重新生成自签证书（带 SAN）"
    echo -e "  ${GREEN}0)${PLAIN} 返回"
    prompt "选择: " sub
    case "$sub" in
        1)
            local pick
            if pick=$(pick_cert_for "$DOMAIN"); then
                apply_server_cert "$(echo "$pick" | cut -f1)" "$(echo "$pick" | cut -f2)" "$DOMAIN" "$(echo "$pick" | cut -f3)"
                verify_deployment
                test_proxy
            else
                echo -e "${YELLOW}没有覆盖 ${DOMAIN} 的现成证书。先到面板申请证书，或选 3 生成自签证书。${PLAIN}"
            fi
            ;;
        2)
            prompt "证书文件路径: " c
            prompt "私钥文件路径: " k
            prompt "该证书对应的域名 [默认: ${DOMAIN}]: " d
            apply_server_cert "$c" "$k" "${d:-$DOMAIN}" "manual"
            verify_deployment
            ;;
        3)
            local nd
            prompt "自签证书用的域名 [默认: ${DOMAIN}]: " nd
            gen_selfsigned "${nd:-$DOMAIN}"
            apply_server_cert "${CERTS_DIR}/server.crt" "${CERTS_DIR}/server.key" "${nd:-$DOMAIN}" "selfsigned"
            verify_deployment
            ;;
        *) return 0 ;;
    esac
    pause
}

uninstall_gost() {
    echo -e "${YELLOW}[警告]${PLAIN} 即将卸载 GOST 服务。"
    prompt "同时删除证书（client.p12 也会没）？[y/N，默认保留]: " del_certs
    systemctl stop gost.service >/dev/null 2>&1 || true
    systemctl disable gost.service >/dev/null 2>&1 || true
    systemctl disable --now gost-cert-watch.timer >/dev/null 2>&1 || true
    rm -f "${SERVICE_FILE}" "${WATCH_SERVICE}" "${WATCH_TIMER}" "${WATCH_SCRIPT}"
    systemctl daemon-reload
    rm -f "${BIN_PATH}" "${GLOBAL_LINK}"
    if [[ "$del_certs" == "y" || "$del_certs" == "Y" ]]; then
        rm -rf "${CONFIG_DIR}"
        echo -e "${GREEN}[成功]${PLAIN} 服务与证书已全部删除。"
    else
        rm -f "${CONFIG_FILE}" "${ENV_FILE}"
        echo -e "${GREEN}[成功]${PLAIN} 服务已卸载；证书保留在 ${CERTS_DIR}"
    fi
}

# ---------------------------------------------------------------- 菜单

main_menu() {
    while true; do
        clear
        echo -e "${GREEN}====================================================${PLAIN}"
        echo -e "${GREEN}     GOST v3 mTLS 双向认证代理管理 (v${SCRIPT_VERSION})${PLAIN}"
        echo -e "${GREEN}====================================================${PLAIN}"
        echo -e " ${GREEN}1)${PLAIN} 安装 / 重新配置（含证书自动匹配）"
        echo -e " ${GREEN}2)${PLAIN} 更换服务端证书（不动端口与客户端证书）"
        echo -e " ${GREEN}3)${PLAIN} 开启客户端证书下载链接 (HTTPS)"
        echo -e " ${GREEN}4)${PLAIN} 重新生成客户端证书"
        echo -e " ${GREEN}5)${PLAIN} 启动服务"
        echo -e " ${GREEN}6)${PLAIN} 停止服务"
        echo -e " ${GREEN}7)${PLAIN} 重启服务"
        echo -e " ${GREEN}8)${PLAIN} 查看连接配置与客户端设置"
        echo -e " ${GREEN}9)${PLAIN} 查看证书状态与本机可用证书"
        echo -e " ${GREEN}10)${PLAIN} 测试连通性与防探测"
        echo -e " ${GREEN}11)${PLAIN} 查看实时日志"
        echo -e " ${GREEN}12)${PLAIN} 卸载"
        echo -e " ${GREEN}0)${PLAIN} 退出"
        echo -e "${GREEN}====================================================${PLAIN}"
        echo -e " 当前状态: $(get_status)"
        echo -e "${GREEN}====================================================${PLAIN}"
        prompt "请选择 [0-12]: " choice
        case "$choice" in
            1) interactive_install ;;
            2) change_server_cert ;;
            3) start_download_server ;;
            4)
                if ! is_installed; then
                    echo -e "${RED}[错误]${PLAIN} 尚未安装。"; sleep 2; continue
                fi
                # shellcheck disable=SC1090
                . "${ENV_FILE}"
                gen_client_cert "${P12_PASS:-123456}"
                systemctl restart gost.service
                echo -e "${GREEN}客户端证书已重新生成（旧 p12 立即失效，需要在客户端重新导入）。${PLAIN}"
                pause
                ;;
            5) systemctl start gost.service; echo -e "${GREEN}已启动${PLAIN}"; sleep 1 ;;
            6) systemctl stop gost.service; echo -e "${YELLOW}已停止${PLAIN}"; sleep 1 ;;
            7) systemctl restart gost.service; echo -e "${GREEN}已重启${PLAIN}"; sleep 1 ;;
            8) show_proxy_info; pause ;;
            9) show_cert_status; pause ;;
            10) test_proxy; pause ;;
            11) journalctl -u gost.service -n 60 --no-pager; pause ;;
            12) uninstall_gost; break ;;
            0) exit 0 ;;
            *) echo -e "${RED}输入无效${PLAIN}"; sleep 1 ;;
        esac
    done
}

# ---------------------------------------------------------------- 入口

check_root

case "${1:-}" in
    install)      interactive_install ;;
    cert)
        case "${2:-}" in
            auto)
                if ! is_installed; then echo -e "${RED}尚未安装${PLAIN}"; exit 1; fi
                . "${ENV_FILE}"
                pick=$(pick_cert_for "$DOMAIN") || { echo -e "${YELLOW}没有覆盖 ${DOMAIN} 的证书${PLAIN}"; exit 1; }
                apply_server_cert "$(echo "$pick" | cut -f1)" "$(echo "$pick" | cut -f2)" "$DOMAIN" "$(echo "$pick" | cut -f3)"
                ;;
            use)
                apply_server_cert "${3:?用法: gost cert use <cert> <key> [域名]}" "${4:?缺少私钥路径}" "${5:-$( . "${ENV_FILE}"; echo "$DOMAIN" )}" "manual"
                ;;
            selfsigned)
                if is_installed; then . "${ENV_FILE}"; fi
                gen_selfsigned "${3:-${DOMAIN:-example.com}}"
                if is_installed; then
                    apply_server_cert "${CERTS_DIR}/server.crt" "${CERTS_DIR}/server.key" "${3:-${DOMAIN:-example.com}}" "selfsigned"
                fi
                ;;
            *)  if is_installed; then show_cert_status; else print_cert_table; fi ;;
        esac
        ;;
    test)         test_proxy ;;
    info|status)  show_proxy_info ;;
    log)          journalctl -u gost.service -n 60 --no-pager ;;
    start)        if systemctl start gost.service; then echo -e "${GREEN}已启动${PLAIN}"; fi ;;
    stop)         if systemctl stop gost.service; then echo -e "${YELLOW}已停止${PLAIN}"; fi ;;
    restart)      if systemctl restart gost.service; then echo -e "${GREEN}已重启${PLAIN}"; fi ;;
    download|dl)  start_download_server ;;
    uninstall)    uninstall_gost ;;
    "" )          main_menu ;;
    *)            main_menu ;;
esac