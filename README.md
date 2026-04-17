# agend-autofix

Auto-diagnose and repair common [AgEnD](https://github.com/suzuke/agend) fleet issues — Unity MCP connectivity, instance crash recovery, WSL networking, and more.

## Quick Start

```bash
# Check everything (auto-repair)
bash agend-autofix.sh

# Diagnosis only, no changes
bash agend-autofix.sh --check-only

# Fix specific module
bash agend-autofix.sh --fix mcp
bash agend-autofix.sh --fix crash
```

## Modules

| Module | What it checks | Auto-fix |
|--------|---------------|----------|
| `mcp` | Unity MCP Server TCP + JSON-RPC connectivity | Diagnoses root cause (WSL networking vs Unity not running) |
| `crash` | AgEnD instance crash loops (`resumeDisabled`) | Resets crash state + restarts instance (after verifying MCP) |
| `ipv6` | IPv6 disabled (prevents Node.js ETIMEDOUT) | Disables IPv6 via sysctl + persists to sysctl.conf |
| `wsl` | WSL2 mirrored networking for localhost interop | Creates/updates .wslconfig |

## Problem Catalog

### Unity MCP Connection Failures (WSL2 → Windows)

**Symptom**: `TCP 連線失敗` or `MCP 未回應` from WSL2.

**Root cause**: WSL2 NAT mode cannot reach Windows `127.0.0.1` services. Solutions tried and failed:
- `netsh portproxy` — WSL NAT packets can't reach Windows portproxy listener
- `socat` forwarding via WSL gateway IP — blocked by Windows firewall + Unity only listens on 127.0.0.1
- Windows firewall rules — not the actual blocker; it's a NAT architecture limitation

**Solution**: WSL2 mirrored networking (`networkingMode=mirrored` in `.wslconfig`). This shares the network stack so localhost works across WSL ↔ Windows.

### Instance Crash Loops

**Symptom**: Instance shows `crash loop — respawn paused` in daemon.log.

**Root cause**: Instance crashes 3+ times rapidly → daemon sets `resumeDisabled=true` to prevent infinite respawn.

Common crash triggers:
- `One or more MCP servers failed to start` — MCP server unreachable at startup (Unity not running, network issue)
- Context overflow — instance hit token limit
- Rate limiting — too many API calls

**Solution**: Fix underlying issue (e.g., ensure MCP is reachable), then reset `crash-state.json` and restart.

### IPv6 ETIMEDOUT

**Symptom**: Node.js `fetch()` calls to external APIs timeout with `ETIMEDOUT`.

**Root cause**: Node.js `undici` prefers IPv6, but IPv6 routing may be broken in WSL2.

**Solution**: Disable IPv6 system-wide via sysctl. Must persist in `/etc/sysctl.conf` to survive WSL restarts.

### IP Helper Port Conflicts (Windows)

**Symptom**: Unity MCP Server can't bind to port 8081/8082 — "address already in use".

**Root cause**: Windows `IP Helper` service (`iphlpsvc`) sometimes grabs these ports.

**Solution**: Stop IP Helper service, or change Unity MCP to different ports. With mirrored networking, portproxy (which depends on IP Helper) is no longer needed.

## Environment

Designed for:
- WSL2 Ubuntu + Windows 11
- Unity MCP for Unity (Streamable HTTP on localhost)
- AgEnD fleet management daemon
- Kiro CLI as agent backend

## License

MIT
