#!/usr/bin/env bash
# agend-autofix.sh — Auto-diagnose and repair common AgEnD fleet issues
# Usage: bash agend-autofix.sh [--check-only] [--fix MODULE] [--verbose]
#
# Modules: mcp, crash, ipv6, wsl, all (default)

set -euo pipefail

# ─── Config ──────────────────────────────────────────────────────────────────
AGEND_DIR="${AGEND_DIR:-$HOME/.agend}"
FLEET_YAML="${AGEND_DIR}/fleet.yaml"
CONFIG_DIR="$HOME/.config/unity-mcp"
MCP_HOST="${UNITY_MCP_HOST:-127.0.0.1}"
VERBOSE=false
CHECK_ONLY=false
FIX_MODULE="all"

# ─── Colors ──────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; NC='\033[0m'

ok()   { printf "${GREEN}✅ %s${NC}\n" "$1"; }
warn() { printf "${YELLOW}⚠️  %s${NC}\n" "$1"; }
fail() { printf "${RED}❌ %s${NC}\n" "$1"; }
info() { printf "${CYAN}ℹ️  %s${NC}\n" "$1"; }
dbg()  { $VERBOSE && printf "   %s\n" "$1" || true; }

FIXES_APPLIED=0
ISSUES_FOUND=0

# ─── Parse args ──────────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --check-only) CHECK_ONLY=true; shift ;;
    --fix)        FIX_MODULE="$2"; shift 2 ;;
    --verbose|-v) VERBOSE=true; shift ;;
    --help|-h)
      echo "Usage: agend-autofix.sh [--check-only] [--fix MODULE] [--verbose]"
      echo "Modules: mcp, crash, ipv6, wsl, all (default)"
      exit 0 ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
done

should_run() { [[ "$FIX_MODULE" == "all" || "$FIX_MODULE" == "$1" ]]; }

# ═══════════════════════════════════════════════════════════════════════════════
# MODULE: Unity MCP connectivity
# ═══════════════════════════════════════════════════════════════════════════════
check_mcp() {
  echo ""
  echo "━━━ Unity MCP Connectivity ━━━"

  # Discover projects from fleet mcp configs or default ports
  declare -A PROJECTS=([pool]=8081 [residual]=8082)

  for project in "${!PROJECTS[@]}"; do
    local port=${PROJECTS[$project]}
    printf "  %-12s (port %s): " "$project" "$port"

    # TCP check
    if ! timeout 3 bash -c "echo >/dev/tcp/$MCP_HOST/$port" 2>/dev/null; then
      fail "TCP 連線失敗"
      ((ISSUES_FOUND++)) || true

      if ! $CHECK_ONLY; then
        # Diagnose: is it a WSL networking issue?
        if [[ -f /proc/version ]] && grep -qi microsoft /proc/version 2>/dev/null; then
          local wslconfig="/mnt/c/Users/$(cmd.exe /C "echo %USERNAME%" 2>/dev/null | tr -d '\r' || echo 'unknown')/.wslconfig"
          if [[ -f "$wslconfig" ]] && grep -q "networkingMode=mirrored" "$wslconfig" 2>/dev/null; then
            warn "  mirrored networking 已設定但連不上 — Unity Editor 可能未啟動 MCP Server"
          else
            warn "  WSL2 未啟用 mirrored networking — localhost 無法互通"
            info "  修復: 在 Windows 建立 .wslconfig 並重啟 WSL"
          fi
        fi
      fi
      continue
    fi

    # MCP initialize check
    local response
    response=$(curl -si -X POST "http://${MCP_HOST}:${port}/mcp" \
      -H "Content-Type: application/json" \
      -H "Accept: application/json, text/event-stream" \
      -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"autofix","version":"1.0"}}}' \
      --max-time 5 2>/dev/null) || true

    if echo "$response" | grep -q "serverInfo"; then
      local version
      version=$(echo "$response" | grep -o '"version":"[^"]*"' | head -1 | cut -d'"' -f4)
      ok "MCP v${version} 正常"
    else
      fail "TCP 通但 MCP 未回應 — Unity MCP Server 可能未啟動"
      ((ISSUES_FOUND++)) || true
    fi
  done
}

# ═══════════════════════════════════════════════════════════════════════════════
# MODULE: AgEnD instance crash recovery
# ═══════════════════════════════════════════════════════════════════════════════
check_crash() {
  echo ""
  echo "━━━ Instance Crash Recovery ━━━"

  if [[ ! -d "$AGEND_DIR/instances" ]]; then
    warn "No instances directory found"
    return
  fi

  for instance_dir in "$AGEND_DIR"/instances/*/; do
    [[ -d "$instance_dir" ]] || continue
    local name
    name=$(basename "$instance_dir")
    local crash_file="$instance_dir/crash-state.json"

    [[ -f "$crash_file" ]] || continue

    local resume_disabled rapid_count
    resume_disabled=$(python3 -c "import json; print(json.load(open('$crash_file')).get('resumeDisabled', False))" 2>/dev/null || echo "false")
    rapid_count=$(python3 -c "import json; print(json.load(open('$crash_file')).get('rapidCrashCount', 0))" 2>/dev/null || echo "0")

    if [[ "$resume_disabled" == "True" || "$resume_disabled" == "true" ]]; then
      fail "$name: crash loop 保護已觸發 (rapidCrashCount=$rapid_count)"
      ((ISSUES_FOUND++)) || true

      if ! $CHECK_ONLY; then
        # Check crash history for root cause
        local crash_history="$instance_dir/crash-history.jsonl"
        if [[ -f "$crash_history" ]]; then
          local last_error
          last_error=$(tail -1 "$crash_history" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('lastOutput','')[:200])" 2>/dev/null || echo "unknown")
          dbg "Last crash output: $last_error"

          if echo "$last_error" | grep -q "MCP servers failed to start"; then
            info "  原因: MCP server 啟動失敗"
            info "  先確認 Unity MCP 連線正常，再重置 crash state"

            # Verify MCP is actually reachable before resetting
            local mcp_ok=true
            for port in 8081 8082; do
              if ! timeout 3 bash -c "echo >/dev/tcp/$MCP_HOST/$port" 2>/dev/null; then
                mcp_ok=false
                break
              fi
            done

            if $mcp_ok; then
              echo '{"rapidCrashCount":0,"lastCrashAt":0,"resumeDisabled":false}' > "$crash_file"
              ok "  已重置 crash state"
              # Restart via agend CLI if available
              if command -v agend &>/dev/null; then
                agend fleet start "$name" 2>/dev/null && ok "  已重啟 $name" || warn "  重啟失敗，請手動執行: agend fleet start $name"
              else
                info "  請手動重啟: agend fleet start $name"
              fi
              ((FIXES_APPLIED++)) || true
            else
              warn "  MCP 仍不可達，先修復 MCP 連線再重啟 instance"
            fi

          else
            # Generic crash — reset and restart
            echo '{"rapidCrashCount":0,"lastCrashAt":0,"resumeDisabled":false}' > "$crash_file"
            ok "  已重置 crash state"
            if command -v agend &>/dev/null; then
              agend fleet start "$name" 2>/dev/null && ok "  已重啟 $name" || warn "  重啟失敗"
            fi
            ((FIXES_APPLIED++)) || true
          fi
        fi
      fi

    elif [[ "$rapid_count" -gt 0 ]]; then
      warn "$name: 有 crash 紀錄 (rapidCrashCount=$rapid_count) 但仍在運行"
    else
      dbg "$name: 正常"
    fi
  done

  # Check for instances that should be running but aren't
  if command -v agend &>/dev/null; then
    local status_output
    status_output=$(agend fleet status 2>/dev/null) || true
    local stopped=0
    stopped=$(echo "$status_output" | grep -c "stopped\|crashed") || true
    if [[ "$stopped" -gt 0 ]]; then
      warn "有 $stopped 個 instance 未在運行"
      echo "$status_output" | grep "stopped\|crashed" | while read -r line; do
        echo "  $line"
      done
    fi
  fi
}

# ═══════════════════════════════════════════════════════════════════════════════
# MODULE: IPv6 check
# ═══════════════════════════════════════════════════════════════════════════════
check_ipv6() {
  echo ""
  echo "━━━ IPv6 Configuration ━━━"

  local ipv6_disabled
  ipv6_disabled=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo "unknown")

  if [[ "$ipv6_disabled" == "1" ]]; then
    ok "IPv6 已禁用（避免 Node.js ETIMEDOUT）"

    # Check persistence
    if grep -q "net.ipv6.conf.all.disable_ipv6.*=.*1" /etc/sysctl.conf 2>/dev/null; then
      ok "已永久寫入 sysctl.conf"
    else
      warn "IPv6 禁用未寫入 sysctl.conf — 重開機會失效"
      ((ISSUES_FOUND++)) || true
      if ! $CHECK_ONLY; then
        echo "net.ipv6.conf.all.disable_ipv6 = 1" | sudo tee -a /etc/sysctl.conf >/dev/null
        echo "net.ipv6.conf.default.disable_ipv6 = 1" | sudo tee -a /etc/sysctl.conf >/dev/null
        ok "已寫入 sysctl.conf"
        ((FIXES_APPLIED++)) || true
      fi
    fi
  else
    warn "IPv6 未禁用 — Node.js 可能走 IPv6 導致 ETIMEDOUT"
    ((ISSUES_FOUND++)) || true
    if ! $CHECK_ONLY; then
      sudo sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1
      sudo sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1
      ok "已即時禁用 IPv6"
      if ! grep -q "net.ipv6.conf.all.disable_ipv6.*=.*1" /etc/sysctl.conf 2>/dev/null; then
        echo "net.ipv6.conf.all.disable_ipv6 = 1" | sudo tee -a /etc/sysctl.conf >/dev/null
        echo "net.ipv6.conf.default.disable_ipv6 = 1" | sudo tee -a /etc/sysctl.conf >/dev/null
        ok "已永久寫入 sysctl.conf"
      fi
      ((FIXES_APPLIED++)) || true
    fi
  fi
}

# ═══════════════════════════════════════════════════════════════════════════════
# MODULE: WSL networking
# ═══════════════════════════════════════════════════════════════════════════════
check_wsl() {
  echo ""
  echo "━━━ WSL Networking ━━━"

  # Only relevant in WSL
  if ! grep -qi microsoft /proc/version 2>/dev/null; then
    info "非 WSL 環境，跳過"
    return
  fi

  ok "WSL2 環境偵測"

  # Check mirrored networking
  local win_user
  win_user=$(cmd.exe /C "echo %USERNAME%" 2>/dev/null | tr -d '\r' || echo "")
  local wslconfig="/mnt/c/Users/${win_user}/.wslconfig"

  if [[ -f "$wslconfig" ]]; then
    if grep -q "networkingMode=mirrored" "$wslconfig" 2>/dev/null; then
      ok "mirrored networking 已設定"

      # Verify it's actually working
      if timeout 2 bash -c "echo >/dev/tcp/127.0.0.1/8081" 2>/dev/null || \
         timeout 2 bash -c "echo >/dev/tcp/127.0.0.1/8082" 2>/dev/null; then
        ok "localhost 互通驗證成功"
      else
        warn "mirrored networking 設定了但 localhost 不通 — 可能需要重啟 WSL"
        ((ISSUES_FOUND++)) || true
      fi
    else
      warn ".wslconfig 存在但未設定 mirrored networking"
      ((ISSUES_FOUND++)) || true
      if ! $CHECK_ONLY; then
        # Check if [wsl2] section exists
        if grep -q "\[wsl2\]" "$wslconfig" 2>/dev/null; then
          if ! grep -q "networkingMode" "$wslconfig"; then
            sed -i '/\[wsl2\]/a networkingMode=mirrored' "$wslconfig"
            ok "已加入 networkingMode=mirrored（需重啟 WSL 生效）"
            ((FIXES_APPLIED++)) || true
          fi
        else
          printf "\n[wsl2]\nnetworkingMode=mirrored\n" >> "$wslconfig"
          ok "已加入 [wsl2] + mirrored networking（需重啟 WSL 生效）"
          ((FIXES_APPLIED++)) || true
        fi
      fi
    fi
  else
    warn ".wslconfig 不存在"
    ((ISSUES_FOUND++)) || true
    if ! $CHECK_ONLY; then
      printf "[wsl2]\nnetworkingMode=mirrored\n" > "$wslconfig"
      ok "已建立 .wslconfig（需重啟 WSL 生效）"
      ((FIXES_APPLIED++)) || true
    fi
  fi
}

# ═══════════════════════════════════════════════════════════════════════════════
# Main
# ═══════════════════════════════════════════════════════════════════════════════
echo "🔧 AgEnD Auto-Fix $(date '+%Y-%m-%d %H:%M:%S')"
echo "   Mode: $(if $CHECK_ONLY; then echo 'check-only'; else echo 'auto-repair'; fi)"
echo "   Module: $FIX_MODULE"

should_run "mcp"   && check_mcp
should_run "crash" && check_crash
should_run "ipv6"  && check_ipv6
should_run "wsl"   && check_wsl

echo ""
echo "━━━ Summary ━━━"
if [[ $ISSUES_FOUND -eq 0 ]]; then
  ok "全部正常，無問題"
elif $CHECK_ONLY; then
  warn "發現 $ISSUES_FOUND 個問題（check-only 模式，未修復）"
else
  info "發現 $ISSUES_FOUND 個問題，修復了 $FIXES_APPLIED 個"
  if [[ $ISSUES_FOUND -gt $FIXES_APPLIED ]]; then
    warn "部分問題需要手動處理（見上方說明）"
  fi
fi
