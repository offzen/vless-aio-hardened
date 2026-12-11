#!/usr/bin/env bash
set -Eeo pipefail

EXPECTED_SHA="${AIO_E2E_EXPECTED_SHA:-}"

validate_candidate_identity() {
  local expected="${1:-}" product="${2:-}" actual
  if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
    echo "FAIL: AIO_E2E_EXPECTED_SHA must be injected as 64 lowercase hex characters" >&2
    return 2
  fi
  [[ -f "$product" ]] || { echo "FAIL: candidate missing: $product" >&2; return 2; }
  actual=$(sha256sum "$product" | awk '{print $1}')
  if [[ "$actual" != "$expected" ]]; then
    echo "FAIL: candidate SHA mismatch: actual=$actual expected=$expected" >&2
    return 1
  fi
}

identity_selftest() {
  local root product actual pass=0
  root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
  product="$root/vless-server.sh"
  actual=$(sha256sum "$product" | awk '{print $1}')

  if validate_candidate_identity "" "$product" >/dev/null 2>&1; then
    echo "FAIL: missing candidate SHA was accepted" >&2; return 1
  fi
  pass=$((pass + 1))
  if validate_candidate_identity not-a-sha "$product" >/dev/null 2>&1; then
    echo "FAIL: malformed candidate SHA was accepted" >&2; return 1
  fi
  pass=$((pass + 1))
  if validate_candidate_identity "$(printf '0%.0s' {1..64})" "$product" >/dev/null 2>&1; then
    echo "FAIL: mismatched candidate SHA was accepted" >&2; return 1
  fi
  pass=$((pass + 1))
  validate_candidate_identity "$actual" "$product" >/dev/null
  pass=$((pass + 1))
  echo "PASS: E2E candidate identity is fail-closed ($pass assertions)"
}

host_main() {
  local root product name tmp image xray_bin xray_assets
  root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
  product="$root/vless-server.sh"
  validate_candidate_identity "$EXPECTED_SHA" "$product" || return $?
  command -v docker >/dev/null || { echo "FAIL: docker missing" >&2; return 1; }
  xray_bin="${XRAY_BIN:-$(command -v xray || true)}"
  [[ -n "$xray_bin" && -x "$xray_bin" ]] || { echo "FAIL: executable xray missing" >&2; return 1; }
  xray_assets="${XRAY_LOCATION_ASSET:-$(dirname -- "$xray_bin")}"
  [[ -f "$xray_assets/geoip.dat" && -f "$xray_assets/geosite.dat" ]] || {
    echo "FAIL: Xray assets missing from $xray_assets" >&2
    return 1
  }

  name="aio-h14-e2e-$$-$RANDOM"
  image="aio-h12-e2e-deps:$$-$RANDOM"
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/aio-h12-e2e.XXXXXX")
  cleanup_host() {
    docker rm -f "$name" >/dev/null 2>&1 || true
    docker image rm -f "$image" >/dev/null 2>&1 || true
    rm -rf -- "$tmp"
  }
  trap cleanup_host EXIT INT TERM

  cat >"$tmp/Dockerfile" <<'EOF'
FROM python:3.12-bookworm
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      ca-certificates curl iproute2 jq openssl procps shellcheck \
 && rm -rf /var/lib/apt/lists/*
EOF
  echo "[host] building disposable dependency image"
  docker build --pull=false -q -t "$image" "$tmp" >/dev/null
  echo "[host] running isolated lifecycle E2E: $name"
  local rc=0
  docker run --rm --name "$name" \
    --network none --cap-drop ALL --cap-add NET_ADMIN --security-opt no-new-privileges \
    --pids-limit 256 --memory 768m --cpus 2 \
    --mount "type=bind,src=$root,dst=/repo,readonly" \
    --mount "type=bind,src=$xray_bin,dst=/usr/local/bin/xray,readonly" \
    --mount "type=bind,src=$xray_assets/geoip.dat,dst=/usr/local/bin/geoip.dat,readonly" \
    --mount "type=bind,src=$xray_assets/geosite.dat,dst=/usr/local/bin/geosite.dat,readonly" \
    -e AIO_E2E_EXPECTED_SHA="$EXPECTED_SHA" \
    -e XRAY_LOCATION_ASSET=/usr/local/bin \
    "$image" bash /repo/tests/test-installer-e2e.sh --inside || rc=$?
  cleanup_host
  trap - EXIT INT TERM
  return "$rc"
}

# Only the bootstrap holds NET_ADMIN, in the container's disconnected namespace.
inside_network_setup() {
  [[ $(ip -o link show | wc -l) == 1 ]] || { echo 'FAIL: expected loopback-only network' >&2; return 1; }
  ip address add 192.0.2.1/32 dev lo
  exec python3 -c '
import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
header = (ctypes.c_uint32 * 2)(0x20080522, 0)
data = (ctypes.c_uint32 * 6)()
if libc.capset(header, data) != 0:
    raise OSError(ctypes.get_errno(), "capset failed")
os.execvp("bash", ["bash", sys.argv[1], "--inside-unprivileged"])
' "$0"
}

inside_main() {
  awk '/^Cap(Eff|Prm|Inh|Amb):/ { n++; if ($2 != "0000000000000000") exit 1 }
       /^NoNewPrivs:/ { n++; if ($2 != 1) exit 1 }
       END { if (n != 5) exit 1 }' /proc/self/status || {
    echo 'FAIL: test payload retained capabilities or lacks no-new-privileges' >&2
    return 1
  }
  set +u
  local sandbox=/sandbox product=/repo/vless-server.sh patched=/sandbox/product.sh
  local server_port=18443 http_port=18080 socks_port=20808
  local uuid0=11111111-1111-4111-8111-111111111111
  local uuid1=22222222-2222-4222-8222-222222222222
  local uuid2=33333333-3333-4333-8333-333333333333
  local uuid_fail=44444444-4444-4444-8444-444444444444
  local pass_count=0

  fail() { echo "not ok $((pass_count + 1)) - $*" >&2; exit 1; }
  ok() { pass_count=$((pass_count + 1)); echo "ok $pass_count - $*"; }
  assert_file() { [[ -f "$1" ]] || fail "missing file: $1"; }
  assert_absent() { [[ ! -e "$1" ]] || fail "unexpected path: $1"; }
  assert_eq() { [[ "$1" == "$2" ]] || fail "$3 (got=$1 want=$2)"; }
  assert_jq() { jq -e "$2" "$1" >/dev/null || fail "$3"; }
  count_svc() { awk -F'|' -v a="$1" -v n="$2" '$1==a && $2==n {c++} END{print c+0}' "$SVC_LOG"; }
  kill_exact() {
    local pid="${1:-}"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 0
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  }

  mkdir -p "$sandbox/etc/vless-reality" "$sandbox/logs" "$sandbox/run" "$sandbox/www"
  validate_candidate_identity "$EXPECTED_SHA" "$product" || fail "container candidate identity rejected"
  shellcheck -S error /repo/tests/test-webroot-ownership.sh /repo/tests/test-installer-e2e.sh || fail "changed fixture ShellCheck error gate"
  echo "PASS: changed fixture ShellCheck error gate (2 files; disposable image only)"
  cp "$product" "$patched"
  cmp -s "$product" "$patched" || fail "container source copy differs from the SHA-bound candidate"
  chmod +x "$patched"
  ok "candidate hash locked and source copy preserved"

  export VLESS_SOURCE_ONLY=1 VLESS_TEST_CFG="$sandbox/etc/vless-reality"
  export VLESS_TEST_LOG_ROOT="$sandbox/logs"
  export WEBROOT_INDEX="$sandbox/www/index.html"
  # shellcheck disable=SC1090
  source "$patched"
  [[ "$CFG" == "$sandbox/etc/vless-reality" ]] || fail "VLESS_TEST_CFG isolation"
  BASH_ARGV0="$patched"

  SVC_LOG="$sandbox/svc.log"
  SYS_LOG="$sandbox/systemctl.log"
  FW_LOG="$sandbox/firewall.log"
  FW_STATE="$sandbox/firewall.state"
  GLOBAL_KILL_HIT="$sandbox/global-kill.hit"
  SERVICE_PID="$sandbox/run/vless-reality.pid"
  ACTIVE_SERVICES="$sandbox/run/services"
  : >"$SVC_LOG"; : >"$SYS_LOG"; : >"$FW_LOG"; : >"$FW_STATE"; : >"$ACTIVE_SERVICES"
  FAIL_NEXT_RESTART=0

  _header() { :; }; _line() { :; }; _dline() { :; }; _item() { :; }; _pause() { :; }
  show_single_protocol_info() { :; }
  select_protocol() { SELECTED_PROTOCOL="vless-ws"; return 0; }
  ask_port() { echo "$server_port"; }
  gen_uuid() { echo "$uuid0"; }
  get_ipv4() { echo "198.51.100.10"; }
  get_ipv6() { echo ""; }
  _has_ipv6() { return 1; }
  _can_dual_stack_listen() { return 1; }
  _listen_addr() { echo "0.0.0.0"; }
  check_dependencies() { return 0; }
  ensure_dual_stack_listen() { return 0; }
  install_deps() { return 0; }
  install_xray() { [[ -x /usr/local/bin/xray ]]; }
  # Offline private TLS only: keep real certificate generation and server rendering.
  setup_cert_and_nginx() { CERT_DOMAIN=""; gen_self_cert localhost; }
  ask_sni_config() { printf '%s\n' localhost; }
  warp_status() { echo "not_configured"; }
  check_cmd() {
    case "$1" in xray|jq|curl|openssl|python3) command -v "$1" >/dev/null ;; *) return 1 ;; esac
  }
  crontab() { echo "crontab|$*" >>"$SYS_LOG"; return 0; }
  killall() { echo "killall|$*" >>"$GLOBAL_KILL_HIT"; return 99; }
  pkill() { echo "pkill|$*" >>"$GLOBAL_KILL_HIT"; return 99; }

  _mark_service() {
    local name="$1" state="$2" t
    t=$(mktemp)
    awk -v n="$name" '$0!=n' "$ACTIVE_SERVICES" >"$t"
    [[ "$state" == active ]] && echo "$name" >>"$t"
    mv "$t" "$ACTIVE_SERVICES"
  }
  _service_is_active() { grep -Fxq -- "$1" "$ACTIVE_SERVICES"; }
  _stop_xray() {
    local pid=""
    [[ -f "$SERVICE_PID" ]] && pid=$(cat "$SERVICE_PID")
    kill_exact "$pid"
    rm -f "$SERVICE_PID"
    _mark_service vless-reality inactive
  }
  _start_xray() {
    /usr/local/bin/xray run -c "$CFG/config.json" >"$sandbox/xray-service.log" 2>&1 &
    local pid=$!
    echo "$pid" >"$SERVICE_PID"
    _mark_service vless-reality active
  }
  svc() {
    local action="$1" name="$2"
    echo "$action|$name" >>"$SVC_LOG"
    case "$action" in
      status)
        if [[ "$name" == vless-reality ]]; then
          [[ -f "$SERVICE_PID" ]] && kill -0 "$(cat "$SERVICE_PID")" 2>/dev/null
        else
          _service_is_active "$name"
        fi
        ;;
      enable) return 0 ;;
      disable) _mark_service "$name" inactive ;;
      stop)
        [[ "$name" == vless-reality ]] && _stop_xray || _mark_service "$name" inactive
        ;;
      start|restart)
        if [[ "$name" == vless-reality ]]; then
          if [[ "$action" == restart && "$FAIL_NEXT_RESTART" == 1 ]]; then
            FAIL_NEXT_RESTART=0
            return 1
          fi
          _stop_xray
          _start_xray
        else
          _mark_service "$name" active
        fi
        ;;
      reload) return 0 ;;
      *) return 1 ;;
    esac
  }
  systemctl() {
    echo "systemctl|$*" >>"$SYS_LOG"
    case "$1" in
      is-active) svc status "${*: -1}" ;;
      stop) svc stop "${*: -1}" ;;
      disable) svc disable "${*: -1}" ;;
      reload|restart|start|enable|daemon-reload|status) return 0 ;;
      *) return 0 ;;
    esac
  }

  _fw_spy() {
    local family="$1"; shift
    echo "$family|$*" >>"$FW_LOG"
    local mode="" chain="" range="" port="" prev="" arg
    for arg in "$@"; do
      if [[ "$prev" == --dport ]]; then range="$arg"; prev=""; continue; fi
      if [[ "$prev" == --to-ports ]]; then port="$arg"; prev=""; continue; fi
      case "$arg" in -D|-A|-C) mode="$arg" ;; PREROUTING|OUTPUT) chain="$arg" ;; --dport|--to-ports) prev="$arg" ;; esac
    done
    local key="$family|$chain|$range|$port" t
    case "$mode" in
      -D)
        grep -Fxq -- "$key" "$FW_STATE" || return 1
        t=$(mktemp); awk -v k="$key" '$0!=k' "$FW_STATE" >"$t"; mv "$t" "$FW_STATE"
        ;;
      -C) grep -Fxq -- "$key" "$FW_STATE" ;;
      -A) grep -Fxq -- "$key" "$FW_STATE" || echo "$key" >>"$FW_STATE" ;;
    esac
  }
  iptables() { _fw_spy iptables "$@"; }
  ip6tables() { _fw_spy ip6tables "$@"; }

  data_plane() {
    local uuid="$1" nonce="$2" client="$sandbox/client.json"
    local http_pid client_pid output="" pid rc config_hash
    local target="http://192.0.2.1:$http_port/" blocked="http://127.0.0.1:$http_port/"
    local -a direct=(curl --noproxy '*' -fsS --max-time 2)
    local -a proxy=(curl --noproxy '' -fsS --max-time 2 --socks5-hostname "127.0.0.1:$socks_port")
    config_hash=$(sha256sum "$CFG/config.json")
    _stop_xray
    /usr/local/bin/xray run -test -c "$CFG/config.json" >/dev/null 2>&1 || fail "runtime server config invalid"
    /usr/local/bin/xray run -c "$CFG/config.json" >"$sandbox/runtime-server.log" 2>&1 &
    pid=$!; echo "$pid" >"$SERVICE_PID"; _mark_service vless-reality active

    NONCE="$nonce" HTTP_PORT="$http_port" python3 -c 'import http.server,os
class H(http.server.BaseHTTPRequestHandler):
 def do_GET(self):
  b=os.environ["NONCE"].encode(); self.send_response(200); self.send_header("Content-Length",str(len(b))); self.end_headers(); self.wfile.write(b)
 def log_message(self,*a): pass
http.server.ThreadingHTTPServer(("0.0.0.0",int(os.environ["HTTP_PORT"])),H).serve_forever()' >"/sandbox/http.log" 2>&1 &
    http_pid=$!
    # 固定叶证书 pin，永不关闭 TLS 校验（26.3.27 与 26.11.9 均支持 pinnedPeerCertSha256）。
    local cert_pin parse_log="$sandbox/client-parse.log"
    cert_pin=$(openssl x509 -in "$CFG/certs/server.crt" -outform DER | sha256sum | awk '{print $1}')
    [[ "$cert_pin" =~ ^[0-9a-f]{64}$ ]] || fail "invalid private certificate pin"
    jq -n --arg id "$uuid" --arg pin "$cert_pin" --argjson sp "$server_port" --argjson lp "$socks_port" --arg path "/e2e" '{
      log:{loglevel:"warning"},
      inbounds:[{listen:"127.0.0.1",port:$lp,protocol:"socks",settings:{auth:"noauth",udp:false}}],
      outbounds:[{protocol:"vless",settings:{vnext:[{address:"127.0.0.1",port:$sp,users:[{id:$id,encryption:"none"}]}]},streamSettings:{network:"ws",security:"tls",tlsSettings:{serverName:"localhost",pinnedPeerCertSha256:$pin},wsSettings:{path:$path}}}]
    }' >"$client"
    /usr/local/bin/xray run -test -c "$client" >"$parse_log" 2>&1 || {
      sed -n '1,40p' "$parse_log" >&2
      fail "client config invalid"
    }
    /usr/local/bin/xray run -c "$client" >"$sandbox/client.log" 2>&1 &
    client_pid=$!
    for _ in $(seq 1 40); do
      output=$("${proxy[@]}" "$target" 2>/dev/null || true)
      [[ "$output" == "$nonce" ]] && break
      sleep 0.2
    done
    [[ "$output" == "$nonce" ]] || fail "real Xray data plane did not return nonce"
    [[ $("${direct[@]}" "$blocked") == "$nonce" ]] || fail "loopback negative-control fixture is not reachable directly"
    rc=0
    "${proxy[@]}" "$blocked" >/dev/null 2>"$sandbox/loopback-proxy.log" || rc=$?
    case "$rc" in
      52|56|97) ;;
      *) fail "expected proxy rejection of loopback, got curl status $rc" ;;
    esac
    [[ $("${proxy[@]}" "$target") == "$nonce" ]] || fail "positive data plane failed after loopback rejection"
    [[ $(sha256sum "$CFG/config.json") == "$config_hash" ]] || fail "data-plane probe changed the generated config"
    kill_exact "$client_pid"; kill_exact "$http_pid"
    [[ -f "$SERVICE_PID" ]] && kill -0 "$(cat "$SERVICE_PID")" 2>/dev/null || fail "runtime Xray server died"
  }

  do_install_server <<< $'1\n/e2e\nY\n'
  assert_jq "$DB_FILE" '.xray["vless-ws"].port == 18443 and .xray["vless-ws"].uuid == "11111111-1111-4111-8111-111111111111" and .xray["vless-ws"].sni == "localhost" and .xray["vless-ws"].path == "/e2e" and .xray["vless-ws-notls"] == null' "installer DB record wrong"
  assert_file "$CFG/certs/server.crt"
  assert_file "$CFG/certs/server.key"
  assert_file "$CFG/config.json"
  assert_jq "$CFG/config.json" '[.inbounds[] | select(.tag=="vless-ws-18443" and .streamSettings.network=="ws" and .streamSettings.security=="tls")] | length == 1' "installer did not render supported WS+TLS"
  /usr/local/bin/xray run -test -c "$CFG/config.json" >/dev/null 2>&1 || fail "generated production config invalid"
  assert_file /etc/systemd/system/vless-reality.service
  grep -Fq -- "$CFG/config.json" /etc/systemd/system/vless-reality.service || fail "unit does not point to private config"
  [[ -L /usr/local/bin/vless && -f /usr/local/bin/vless-server.sh ]] || fail "shortcut missing"
  cmp -s "$patched" /usr/local/bin/vless-server.sh || fail "shortcut copied wrong source"
  ok "actual do_install_server created DB, valid config, unit, service, and shortcut"

  data_plane "$uuid0" nonce-install
  ok "real Xray client-server-HTTP data plane passed after install"

  local before after
  before=$(count_svc restart vless-reality)
  db_add_user xray vless-ws alice "$uuid1" 0
  after=$(count_svc restart vless-reality)
  assert_eq "$after" "$((before + 1))" "add alice did not trigger exactly one restart"
  assert_jq "$CFG/config.json" '[.inbounds[] | select(.tag=="vless-ws-18443") | .settings.clients[] | select(.id=="22222222-2222-4222-8222-222222222222")] | length == 1' "alice missing from config"
  data_plane "$uuid1" nonce-alice
  # 审计回归：安装后立即添加首个用户，不得让刚发给原用户的链接失效
  assert_jq "$CFG/config.json" '[.inbounds[] | select(.tag=="vless-ws-18443") | .settings.clients[] | select(.id=="11111111-1111-4111-8111-111111111111")] | length == 1' "original installer user was dropped from config after adding the first user"
  assert_jq "$DB_FILE" '[.xray["vless-ws"].users[] | select(.name=="default" and .uuid=="11111111-1111-4111-8111-111111111111")] | length == 1' "original installer user was not preserved as default"
  data_plane "$uuid0" nonce-original-after-add
  ok "db_add_user rebuilt/restarted once; alice AND the original installer user both pass the real data plane"

  before=$(count_svc restart vless-reality)
  db_add_user xray vless-ws bob "$uuid2" 0
  after=$(count_svc restart vless-reality)
  assert_eq "$after" "$((before + 1))" "add bob did not trigger exactly one restart"
  before=$after
  db_del_user xray vless-ws alice
  after=$(count_svc restart vless-reality)
  assert_eq "$after" "$((before + 1))" "delete alice did not trigger exactly one restart"
  assert_jq "$DB_FILE" '([.xray["vless-ws"].users[] | select(.name=="bob")] | length == 1) and ([.xray["vless-ws"].users[] | select(.name=="alice")] | length == 0)' "user DB mutation wrong"
  data_plane "$uuid2" nonce-bob
  ok "db_del_user rebuilt/restarted once and remaining bob data plane passed"

  FAIL_NEXT_RESTART=1
  set +e
  db_add_user xray vless-ws failcase "$uuid_fail" 0
  local failure_rc=$?
  set -e
  [[ "$failure_rc" -ne 0 ]] || fail "restart failure was reported as success"
  assert_jq "$DB_FILE" '[.xray["vless-ws"].users[] | select(.name=="failcase" and .uuid=="44444444-4444-4444-8444-444444444444")] | length == 1' "failed restart lost durable DB mutation"
  assert_jq "$CFG/config.json" '[.inbounds[] | select(.tag=="vless-ws-18443") | .settings.clients[] | select(.id=="44444444-4444-4444-8444-444444444444")] | length == 1' "failed restart lost generated config"
  [[ -f "$SERVICE_PID" ]] && kill -0 "$(cat "$SERVICE_PID")" 2>/dev/null || fail "restart failure killed prior service"
  db_del_user xray vless-ws failcase
  ok "restart failure returned nonzero while preserving DB/config and prior process"

  local hy1='{"port":31001,"password":"hy-pass-1","sni":"example.com","hop_enable":1,"hop_start":32001,"hop_end":32010}'
  local hy2='{"port":31002,"password":"hy-pass-2","sni":"example.net","hop_enable":1,"hop_start":32101,"hop_end":32110}'
  db_add singbox hy2 "$hy1"
  db_add_port singbox hy2 "$hy2"
  mkdir -p "$CFG/certs/hy2"
  echo cert-sentinel >"$CFG/certs/hy2/server.crt"
  for family in iptables ip6tables; do
    for chain in PREROUTING OUTPUT; do
      echo "$family|$chain|32001:32010|31001" >>"$FW_STATE"
      echo "$family|$chain|32101:32110|31002" >>"$FW_STATE"
    done
  done
  echo 'iptables|OUTPUT|39990:39999|39999' >>"$FW_STATE"

  local choice
  choice=$(get_installed_protocols | awk '$0=="hy2"{print NR}')
  uninstall_specific_protocol <<< "$choice
1
y"
  assert_jq "$DB_FILE" '.singbox.hy2 | type=="array" and length==1 and .[0].port==31002' "partial HY2 DB cleanup wrong"
  assert_file "$CFG/certs/hy2/server.crt"
  grep -Fq 'iptables|OUTPUT|39990:39999|39999' "$FW_STATE" || fail "third-party NAT sentinel removed"
  grep -q '31001' "$FW_STATE" && fail "selected HY2 NAT rule survived partial uninstall"
  grep -q '31002' "$FW_STATE" || fail "other HY2 NAT rule removed by partial uninstall"
  ok "partial uninstall removed only selected v4/v6 NAT ownership and retained cert/other rules"

  choice=$(get_installed_protocols | awk '$0=="hy2"{print NR}')
  uninstall_specific_protocol <<< "$choice
y"
  jq -e '.singbox.hy2 == null' "$DB_FILE" >/dev/null || fail "last HY2 port remained in DB"
  assert_absent "$CFG/certs/hy2"
  grep -q '31002' "$FW_STATE" && fail "last HY2 NAT rule survived"
  assert_eq "$(grep -c -- '|-t nat -D ' "$FW_LOG")" "8" "unexpected NAT delete spy count"
  grep -Fq 'iptables|OUTPUT|39990:39999|39999' "$FW_STATE" || fail "third-party NAT sentinel lost after last port"
  ok "last-port uninstall removed protocol cert and only its remaining NAT rules"

  # 审计回归（测试缺口）：贯穿真实的生产 CLI 入口。升级流程最终执行的是替换后脚本的
  # `--apply-configs`；这里以独立进程（非 SOURCE_ONLY、真实 /etc/vless-reality、真实 CLI 分派与退出码）
  # 覆盖「有效库 / 有效空库 / 损坏库」三种输入，损坏库不得零操作返回成功。
  local prod=/etc/vless-reality rc cfg_hash
  rm -rf "$prod"; cp -a "$CFG" "$prod"
  rm -f "$prod/config.json"
  rc=0; env -u VLESS_SOURCE_ONLY -u VLESS_TEST_CFG -u VLESS_TEST_LOG_ROOT /usr/local/bin/vless-server.sh --apply-configs >"$sandbox/apply-valid.log" 2>&1 || rc=$?
  assert_eq "$rc" "0" "production --apply-configs failed on a valid DB: $(tail -n 3 "$sandbox/apply-valid.log" | tr '\n' ' ')"
  assert_file "$prod/config.json"
  /usr/local/bin/xray run -test -c "$prod/config.json" >/dev/null 2>&1 || fail "production --apply-configs produced an invalid config"
  cfg_hash=$(sha256sum "$prod/config.json")
  cp -a "$prod/db.json" "$sandbox/db.good.json"
  head -c 40 "$sandbox/db.good.json" >"$prod/db.json"
  rc=0; env -u VLESS_SOURCE_ONLY -u VLESS_TEST_CFG -u VLESS_TEST_LOG_ROOT /usr/local/bin/vless-server.sh --apply-configs >"$sandbox/apply-corrupt.log" 2>&1 || rc=$?
  [[ "$rc" -ne 0 ]] || fail "production --apply-configs returned success on a truncated DB"
  [[ $(sha256sum "$prod/config.json") == "$cfg_hash" ]] || fail "corrupt-DB apply changed the previous config"
  echo '{"version":"4.0.0","xray":false,"singbox":{},"meta":{}}' >"$prod/db.json"
  rc=0; env -u VLESS_SOURCE_ONLY -u VLESS_TEST_CFG -u VLESS_TEST_LOG_ROOT /usr/local/bin/vless-server.sh --apply-configs >"$sandbox/apply-bool.log" 2>&1 || rc=$?
  [[ "$rc" -ne 0 ]] || fail "production --apply-configs accepted boolean xray=false DB as empty"
  [[ $(sha256sum "$prod/config.json") == "$cfg_hash" ]] || fail "boolean-core DB apply changed the previous config"
  echo '{"version":"4.0.0","xray":{},"singbox":{},"meta":{}}' >"$prod/db.json"
  rc=0; env -u VLESS_SOURCE_ONLY -u VLESS_TEST_CFG -u VLESS_TEST_LOG_ROOT /usr/local/bin/vless-server.sh --apply-configs >"$sandbox/apply-empty.log" 2>&1 || rc=$?
  assert_eq "$rc" "0" "production --apply-configs must succeed as a no-op on a valid empty DB"
  [[ $(sha256sum "$prod/config.json") == "$cfg_hash" ]] || fail "empty-DB apply touched the existing config"

  # 复审回归 T01：双核心（Xray + Sing-box 共存）经菜单 12 替换脚本并起真实新进程 --apply-configs，
  # 验证双核心同时成功与单核心重载失败传递（仅替换下载源与 systemctl 边界）。
  mkdir -p "$prod/certs/hy2" "$sandbox/t01-bin" "$sandbox/t01-cache"
  cp -a "$prod/certs/server.crt" "$prod/certs/hy2/server.crt"
  cp -a "$prod/certs/server.key" "$prod/certs/hy2/server.key"
  jq '.singbox.hy2 = {"port":31443,"password":"t01-hy2-pass","sni":"localhost"}' "$sandbox/db.good.json" >"$prod/db.json"
  cat >"$sandbox/t01-bin/systemctl" <<'EOF'
#!/bin/bash
echo "systemctl|$*" >>"$T01_SVC_LOG"
case "$1" in
  is-active) echo active; exit 0 ;;
  restart)
    u="${*: -1}"
    [[ "$u" == "${T01_FAIL_UNIT:-}" ]] && exit 1
    exit 0
    ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$sandbox/t01-bin/systemctl"
  local t01_old="$sandbox/t01-installed.sh" t01_svclog="$sandbox/t01-svc.log"
  sed -e 's@^readonly VERSION=.*@readonly VERSION="3.4.10-h15"@' \
      -e 's@^readonly VERSION_CACHE_DIR=.*@readonly VERSION_CACHE_DIR="'"$sandbox"'/t01-cache"@' \
      "$product" >"$t01_old"
  chmod +x "$t01_old"
  cp "$t01_old" "$sandbox/t01-before.sh"
  : >"$t01_svclog"
  rm -f "$prod/config.json" "$prod/singbox.json" "$prod/.reload-pending.xray" "$prod/.reload-pending.singbox"
  rc=0
  T01_SVC_LOG="$t01_svclog" T01_FAIL_UNIT="" PATH="$sandbox/t01-bin:$PATH" \
    env -u VLESS_SOURCE_ONLY -u VLESS_TEST_CFG -u VLESS_TEST_LOG_ROOT \
    bash -c '
      export VLESS_SOURCE_ONLY=1; source "$0"; export VLESS_SOURCE_ONLY=0
      _header() { :; }; _line() { :; }; _info() { :; }; _ok() { :; }; _warn() { :; }
      _init_version_cache() { mkdir -p "$VERSION_CACHE_DIR"; }
      _fetch_script_tmp() { local f; f=$(mktemp "'"$sandbox"'/t01-dl.XXXXXX") || return 1; cp "'"$product"'" "$f" || return 1; printf "%s\n" "$f"; }
      _fetch_manifest_sha() { sha256sum "'"$product"'" | awk "{print \$1}"; }
      do_update
    ' "$t01_old" <<<"y" >"$sandbox/t01-ok.log" 2>&1 || rc=$?
  assert_eq "$rc" "0" "T01 dual-core menu-12 update failed: $(tail -n 3 "$sandbox/t01-ok.log" | tr '\n' ' ')"
  cmp -s "$t01_old" "$product" || fail "T01 menu-12 did not install exact candidate bytes"
  cmp -s "$t01_old.bak" "$sandbox/t01-before.sh" || fail "T01 menu-12 backup mismatch"
  assert_file "$prod/config.json"
  assert_file "$prod/singbox.json"
  /usr/local/bin/xray run -test -c "$prod/config.json" >/dev/null 2>&1 || fail "T01 dual-core Xray config invalid"
  grep -Fq 'systemctl|restart vless-reality' "$t01_svclog" || fail "T01 dual-core did not restart Xray"
  grep -Fq 'systemctl|restart vless-singbox' "$t01_svclog" || fail "T01 dual-core did not restart Sing-box"

  # 单核重载失败传递（vless-singbox 重启失败 → 菜单返回非 0 且保留备份）
  cp "$sandbox/t01-before.sh" "$t01_old"
  rm -f "$t01_old.bak" "$prod/.reload-pending.xray" "$prod/.reload-pending.singbox"
  : >"$t01_svclog"
  rc=0
  T01_SVC_LOG="$t01_svclog" T01_FAIL_UNIT="vless-singbox" PATH="$sandbox/t01-bin:$PATH" \
    env -u VLESS_SOURCE_ONLY -u VLESS_TEST_CFG -u VLESS_TEST_LOG_ROOT \
    bash -c '
      export VLESS_SOURCE_ONLY=1; source "$0"; export VLESS_SOURCE_ONLY=0
      _header() { :; }; _line() { :; }; _info() { :; }; _ok() { :; }; _warn() { :; }
      _init_version_cache() { mkdir -p "$VERSION_CACHE_DIR"; }
      _fetch_script_tmp() { local f; f=$(mktemp "'"$sandbox"'/t01-dl.XXXXXX") || return 1; cp "'"$product"'" "$f" || return 1; printf "%s\n" "$f"; }
      _fetch_manifest_sha() { sha256sum "'"$product"'" | awk "{print \$1}"; }
      do_update
    ' "$t01_old" <<<"y" >"$sandbox/t01-fail.log" 2>&1 || rc=$?
  [[ "$rc" -ne 0 ]] || fail "T01 single-core reload failure returned 0"
  cmp -s "$t01_old.bak" "$sandbox/t01-before.sh" || fail "T01 failure path lost usable backup"
  assert_file "$prod/.reload-pending.singbox"
  assert_absent "$prod/.reload-pending.xray"

  rm -rf "$prod"
  ok "production --apply-configs CLI & dual-core menu-12 upgrade: valid/corrupt/bool/empty DB and partial failure propagation verified"

  mkdir -p /etc/systemd/system
  echo shared-caddy > /etc/systemd/system/shared-caddy.service
  cat >/usr/local/bin/caddy <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod +x /usr/local/bin/caddy
  # 完整入口回归：WARP 及路由配置在任一锁失败时必须原样保留。
  eval "$(declare -f _lockdir_acquire | sed '1s/_lockdir_acquire/e2e_original_lockdir_acquire/')"
  eval "$(declare -f uninstall_warp_official | sed '1s/uninstall_warp_official/e2e_original_uninstall_warp_official/')"
  local failed warp_mode before_files after_files lock_path
  warp_status() { echo configured; }
  uninstall_warp_official() { echo unexpected >"$sandbox/warp-uninstall.hit"; return 99; }
  for warp_mode in wgcf official; do
    _db_apply --arg mode "$warp_mode" '.routing = {warp_mode:$mode,warp_official_owned:true,rules:[{target:"sentinel"}]}'
    printf 'warp-sentinel' >"$CFG/warp.json"
    for failed in xray singbox traffic db.json; do
      printf 'stopped-empty-sentinel' >"$CFG/.singbox-stopped-empty"
      printf 'stale-placeholder-sentinel' >"$WEBROOT_PLACEHOLDER_META"
      # 主动停服/站点清理的两个状态是契约明确的例外；其余原有文件全部受保护。
      before_files=$(find "$CFG" -type f ! -name '*.lock.flock' ! -path "$CFG/.singbox-stopped-empty" ! -path "$WEBROOT_PLACEHOLDER_META" -exec sha256sum {} + | sort)
      _lockdir_acquire() {
        [[ "$1" == *"$failed.lock" ]] && return 1
        e2e_original_lockdir_acquire "$@"
      }
      rc=0
      do_uninstall <<< $'y\n' >"$sandbox/uninstall-lock.log" 2>&1 || rc=$?
      [[ "$rc" -ne 0 ]] || fail "full uninstall $warp_mode/$failed returned success"
      grep -q '卸载完成' "$sandbox/uninstall-lock.log" && fail "lock failure reported uninstall success"
      after_files=$(find "$CFG" -type f ! -name '*.lock.flock' -exec sha256sum {} + | sort)
      assert_eq "$after_files" "$before_files" "full uninstall $warp_mode/$failed changed protected files"
      grep -q '已保留核心配置、数据库/分流规则、WARP配置及凭据' "$sandbox/uninstall-lock.log" || fail "missing protected-config lock failure reason"
      grep -q '含自动停服标记及站点归属记录' "$sandbox/uninstall-lock.log" || fail "missing intentional-state cleanup notice"
      assert_absent "$CFG/.singbox-stopped-empty"
      assert_absent "$WEBROOT_PLACEHOLDER_META"
      assert_absent "$sandbox/warp-uninstall.hit"
      for lock_path in "$CFG/.reload-apply.xray.lock" "$CFG/.reload-apply.singbox.lock" "$CFG/cache/traffic.lock" "$DB_FILE.lock"; do
        assert_absent "$lock_path"
        [[ -z "${_LOCK_FD[$lock_path]:-}" && "${_LOCK_DEPTH[$lock_path]:-0}" == 0 ]] || fail "leaked lock ownership: $lock_path"
      done
    done
    _lockdir_acquire() { e2e_original_lockdir_acquire "$@"; }
  done
  uninstall_warp_official() { e2e_original_uninstall_warp_official "$@"; }
  _db_apply '.routing.warp_mode = "wgcf"'
  echo "PASS: full do_uninstall entry preserves WARP/config/routing and explicitly clears stop/site state at all four lock failures (wgcf + official)"
  # 仍属于原完整卸载组；所有原有成功/幂等断言继续执行。
  do_uninstall <<< $'y\n'
  assert_absent "$DB_FILE"
  assert_absent "$CFG/config.json"
  assert_absent /usr/local/bin/vless
  assert_file /usr/local/bin/caddy
  assert_file /etc/systemd/system/shared-caddy.service
  [[ ! -s "$GLOBAL_KILL_HIT" ]] || fail "global kill command was invoked"
  do_uninstall <<< $'y\n'
  [[ ! -s "$GLOBAL_KILL_HIT" ]] || fail "idempotent uninstall invoked global kill"
  grep -Fq 'iptables|OUTPUT|39990:39999|39999' "$FW_STATE" || fail "full uninstall removed third-party firewall state"
  ok "full uninstall was idempotent, removed project state, and preserved shared Caddy/sentinels"

  _stop_xray
  echo "1..$pass_count"
  echo "PASS: $pass_count lifecycle groups; container isolation + real Xray data plane verified"
}

case "${1:-}" in
  --inside) inside_network_setup ;;
  --inside-unprivileged) inside_main ;;
  --identity-selftest) identity_selftest ;;
  "") host_main ;;
  *) echo "Usage: AIO_E2E_EXPECTED_SHA=<sha256> $0 [--identity-selftest]" >&2; exit 2 ;;
esac
