#!/usr/bin/env bash
#
# linux-baseline audit
#
# Read-only check of the controls the linux_baseline Ansible role applies.
# Every check reads configuration or asks a service for its state. Nothing is
# changed, so it is safe to run on a production box.
#
# Usage:
#   sudo ./scripts/audit.sh
#
# Exit status:
#   0  every check passed
#   1  at least one check failed
#   2  the script could not run (not root)

set -uo pipefail
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH

SYSCTL_FILE="/etc/sysctl.d/99-baseline-sysctl.conf"
AUTO_UPGRADES_FILE="/etc/apt/apt.conf.d/20auto-upgrades"
NODE_EXPORTER_URL="http://127.0.0.1:9100/metrics"

passed=0
failed=0

if [[ ${EUID} -ne 0 ]]; then
  printf 'error: run this as root, for example: sudo %s\n' "$0" >&2
  exit 2
fi

row() {
  printf '%-6s %-40s %s\n' "$1" "$2" "$3"
}

pass() {
  passed=$((passed + 1))
  row PASS "$1" "$2"
}

fail() {
  failed=$((failed + 1))
  row FAIL "$1" "$2"
}

# Value of a keyword in the running sshd configuration, lowercased.
sshd_effective() {
  sshd -T 2>/dev/null | awk -v key="$1" 'tolower($1) == key { print tolower($2); exit }'
}

expect_sshd() {
  local name=$1 key=$2 want=$3 got
  got=$(sshd_effective "${key}")
  if [[ ${got} == "${want}" ]]; then
    pass "${name}" "${key} = ${got}"
  else
    fail "${name}" "${key} = ${got:-unset}, expected ${want}"
  fi
}

printf 'linux-baseline audit\n'
printf 'host: %s\n' "$(hostname)"
printf 'date: %s\n\n' "$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
row RESULT CONTROL DETAIL
row ------ ---------------------------------------- ------------------------------

# SSH
if sshd -t >/dev/null 2>&1; then
  pass sshd_config_valid "sshd -t accepts the configuration"
else
  fail sshd_config_valid "sshd -t rejects the configuration"
fi
expect_sshd sshd_password_auth_disabled passwordauthentication no
expect_sshd sshd_root_login_disabled permitrootlogin no
expect_sshd sshd_empty_passwords_disabled permitemptypasswords no
expect_sshd sshd_x11_forwarding_disabled x11forwarding no

# Firewall
ufw_report=$(ufw status verbose 2>/dev/null)
if grep -q '^Status: active' <<<"${ufw_report}"; then
  pass ufw_active "Status: active"
else
  fail ufw_active "the firewall is not active"
fi
if grep -q '^Default: deny (incoming)' <<<"${ufw_report}"; then
  pass ufw_default_deny_incoming "Default: deny (incoming)"
else
  fail ufw_default_deny_incoming "incoming traffic is not denied by default"
fi
ssh_port=$(sshd_effective port)
if ufw status 2>/dev/null | grep -qE "^${ssh_port}/tcp +(LIMIT|ALLOW)"; then
  pass ufw_ssh_allowed "port ${ssh_port}/tcp has a rule"
else
  fail ufw_ssh_allowed "no rule for port ${ssh_port}/tcp"
fi

# fail2ban
if systemctl is-active --quiet fail2ban 2>/dev/null; then
  pass fail2ban_active "service active"
else
  fail fail2ban_active "service not active"
fi
if fail2ban-client status sshd >/dev/null 2>&1; then
  pass fail2ban_sshd_jail "jail sshd is running"
else
  fail fail2ban_sshd_jail "jail sshd is not running"
fi

# sysctl: every setting in the drop-in has to be live, not just written down
if [[ -r ${SYSCTL_FILE} ]]; then
  while read -r key want; do
    got=$(sysctl -n "${key}" 2>/dev/null)
    if [[ ${got} == "${want}" ]]; then
      pass "sysctl_${key}" "${got}"
    else
      fail "sysctl_${key}" "${got:-unset}, expected ${want}"
    fi
  done < <(awk -F'=' '/^[[:space:]]*[a-z]/ {gsub(/[[:space:]]/, "", $1); gsub(/[[:space:]]/, "", $2); print $1, $2}' "${SYSCTL_FILE}")
else
  fail sysctl_dropin "${SYSCTL_FILE} is missing"
fi

# Unattended upgrades
if dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null | grep -q 'install ok installed'; then
  pass unattended_upgrades_installed "package installed"
else
  fail unattended_upgrades_installed "package missing"
fi
if grep -qE 'Unattended-Upgrade "1"' "${AUTO_UPGRADES_FILE}" 2>/dev/null; then
  pass unattended_upgrades_enabled "periodic upgrades enabled"
else
  fail unattended_upgrades_enabled "periodic upgrades not enabled"
fi

# Time
if systemctl is-active --quiet chrony 2>/dev/null; then
  pass chrony_active "service active"
else
  fail chrony_active "service not active"
fi

# node_exporter
if systemctl is-active --quiet prometheus-node-exporter 2>/dev/null; then
  pass node_exporter_active "service active"
else
  fail node_exporter_active "service not active"
fi
# curl is not on every minimal image, so fall back to a plain HTTP GET over
# bash's /dev/tcp and look for a real metric line.
scrapes_metrics() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsS -o /dev/null --max-time 5 "${NODE_EXPORTER_URL}"
    return
  fi
  local host_port body
  host_port=${NODE_EXPORTER_URL#http://}
  host_port=${host_port%%/*}
  body=$( { exec 3<>"/dev/tcp/${host_port%:*}/${host_port#*:}" &&
    printf 'GET /metrics HTTP/1.0\r\nHost: %s\r\n\r\n' "${host_port%:*}" >&3 &&
    timeout 5 cat <&3; } 2>/dev/null )
  grep -q 'node_exporter_build_info' <<<"${body}"
}
if scrapes_metrics; then
  pass node_exporter_scraping "metrics reachable on ${NODE_EXPORTER_URL}"
else
  fail node_exporter_scraping "metrics not reachable on ${NODE_EXPORTER_URL}"
fi

printf '\n%d passed, %d failed\n' "${passed}" "${failed}"
if (( failed > 0 )); then
  exit 1
fi
exit 0
