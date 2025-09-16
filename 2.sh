#!/usr/bin/env bash
set -euo pipefail

# ====== 已填入你的配置（不用改） ======
USERNAME="regretted"            # 你提供的账号
PASSWORD="Lm056810."            # 你提供的密码
SSH_PUBKEY=""                   # 若需要可把公钥粘贴到这里
NOPASSWD_SUDO="1"               # 1 = 免密 sudo
SHELL_PATH="/bin/bash"
# =======================================

# 全局保存端口数组
declare -a SSHD_PORTS=()

red(){ echo -e "\033[31m$*\033[0m"; }
green(){ echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }
info(){ echo -e "\033[36m[INFO]\033[0m $*"; }

require_root() {
  if [[ $EUID -ne 0 ]]; then red "请使用 root 或 sudo 运行：sudo bash $0"; exit 1; fi
}

detect_os() {
  [[ -f /etc/os-release ]] && . /etc/os-release && info "检测到系统：${NAME:-unknown} ${VERSION_ID:-}"
}

ensure_pkg_mgr() {
  if command -v dnf >/dev/null 2>&1; then PKG=dnf
  elif command -v yum >/dev/null 2>&1; then PKG=yum
  elif command -v apt-get >/dev/null 2>&1; then PKG=apt
  elif command -v zypper >/dev/null 2>&1; then PKG=zypper
  elif command -v pacman >/dev/null 2>&1; then PKG=pacman
  elif command -v apk >/dev/null 2>&1; then PKG=apk
  else red "未识别的包管理器（dnf/yum/apt/zypper/pacman/apk 均不存在）。"; exit 1; fi
  info "包管理器：$PKG"
}

pkg_install() {
  case "$PKG" in
    dnf|yum) $PKG -y install "$@";;
    apt) apt-get update -y; apt-get install -y "$@";;
    zypper) zypper --non-interactive install -y "$@";;
    pacman) pacman -Sy --noconfirm "$@";;
    apk) apk add --no-cache "$@";;
  esac
}

ensure_sudo_installed() {
  command -v sudo >/dev/null 2>&1 || { green "安装 sudo..."; pkg_install sudo; }
}

get_openssh_pkg_name() {
  case "$PKG" in pacman|zypper|apk) echo "openssh";; *) echo "openssh-server";; esac
}

ensure_sshd() {
  local ssh_pkg; ssh_pkg="$(get_openssh_pkg_name)"
  if ! command -v sshd >/dev/null 2>&1; then
    info "安装 $ssh_pkg ..."
    pkg_install "$ssh_pkg"
  else
    info "已检测到 sshd。"
  fi
  enable_and_restart_service "sshd" "ssh"
}

enable_and_restart_service() {
  local svc=""
  for cand in "$@"; do
    if command -v systemctl >/dev/null 2>&1; then
      if systemctl list-unit-files | grep -q "^${cand}\.service"; then svc="$cand"; break; fi
    else
      if [[ -x "/etc/init.d/$cand" ]] || command -v service >/dev/null 2>&1; then svc="$cand"; break; fi
    fi
  done
  [[ -z "$svc" ]] && svc="$1"
  info "启用并重启服务：$svc"
  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable "$svc" >/dev/null 2>&1 || true
    systemctl restart "$svc"
  elif command -v rc-update >/dev/null 2>&1; then
    rc-update add "$svc" default || true
    service "$svc" restart || /etc/init.d/"$svc" restart || true
  else
    command -v update-rc.d >/dev/null 2>&1 && update-rc.d "$svc" defaults || true
    service "$svc" restart || /etc/init.d/"$svc" restart || true
  fi
}

create_user() {
  if id "$USERNAME" >/dev/null 2>&1; then
    yellow "用户 $USERNAME 已存在，跳过创建。"
    usermod -s "$SHELL_PATH" "$USERNAME" || true
  else
    green "创建用户 $USERNAME ..."
    useradd -m -s "$SHELL_PATH" "$USERNAME"
  fi
}

set_password() {
  echo "${USERNAME}:${PASSWORD}" | chpasswd
  green "密码已设置。"
}

add_to_admin_group() {
  if getent group wheel >/dev/null 2>&1; then
    green "将 $USERNAME 加入 wheel 组..."; usermod -aG wheel "$USERNAME" || true
  elif getent group sudo >/dev/null 2>&1; then
    green "将 $USERNAME 加入 sudo 组..."; usermod -aG sudo "$USERNAME" || true
  else
    yellow "未找到 wheel/sudo 组，跳过加组。"
  fi
}

enable_user_sudo() {
  mkdir -p /etc/sudoers.d
  local FILE="/etc/sudoers.d/99-${USERNAME}"
  if [[ "$NOPASSWD_SUDO" == "1" ]]; then
    echo "${USERNAME} ALL=(ALL) NOPASSWD: ALL" > "$FILE"
  else
    echo "${USERNAME} ALL=(ALL) ALL" > "$FILE"
  fi
  chmod 440 "$FILE"
  visudo -cf "$FILE" >/dev/null || { red "sudoers 校验失败：$FILE"; rm -f "$FILE"; exit 1; }
  green "已为用户 ${USERNAME} 启用 sudo（$( [[ $NOPASSWD_SUDO == 1 ]] && echo '免密' || echo '需密码' )）。"
}

setup_ssh_key() {
  [[ -z "$SSH_PUBKEY" ]] && return 0
  green "为 $USERNAME 配置 SSH 公钥登录..."
  local HOME_DIR AUTH
  HOME_DIR="$(getent passwd "$USERNAME" | cut -d: -f6)"
  install -d -m 700 -o "$USERNAME" -g "$USERNAME" "$HOME_DIR/.ssh"
  AUTH="$HOME_DIR/.ssh/authorized_keys"
  grep -Fqx "$SSH_PUBKEY" "$AUTH" 2>/dev/null || echo "$SSH_PUBKEY" >> "$AUTH"
  chown "$USERNAME:$USERNAME" "$AUTH"
  chmod 600 "$AUTH"
  command -v restorecon >/dev/null 2>&1 && restorecon -R "$HOME_DIR/.ssh" || true
  green "SSH 公钥已写入 $AUTH"
}

# 解析 sshd 实际端口（支持多端口）
get_sshd_ports() {
  local ports=()
  if command -v sshd >/dev/null 2>&1; then
    while IFS= read -r p; do [[ -n "$p" ]] && ports+=("$p"); done < <(sshd -T 2>/dev/null | awk '/^port /{print $2}' | sort -u)
  fi
  if [[ ${#ports[@]} -eq 0 && -r /etc/ssh/sshd_config ]]; then
    while IFS= read -r p; do [[ -n "$p" ]] && ports+=("$p"); done < <(grep -iE '^[[:space:]]*Port[[:space:]]+[0-9]+' /etc/ssh/sshd_config | sed -E 's/.*Port[[:space:]]+([0-9]+).*/\1/' | sort -u)
  fi
  [[ ${#ports[@]} -eq 0 ]] && ports=("22")
  printf '%s\n' "${ports[@]}"
}

# firewalld → ufw → nftables → iptables
open_firewalld_if_present() {
  command -v firewall-cmd >/dev/null 2>&1 || return 1
  info "检测到 firewalld，放行端口：${SSHD_PORTS[*]}"
  command -v systemctl >/dev/null 2>&1 && { systemctl enable firewalld >/dev/null 2>&1 || true; systemctl start firewalld || true; }
  for port in "${SSHD_PORTS[@]}"; do
    [[ "$port" == "22" ]] && firewall-cmd --permanent --add-service=ssh || firewall-cmd --permanent --add-port="${port}/tcp"
  done
  firewall-cmd --reload || true
  green "firewalld 已放行：${SSHD_PORTS[*]}/tcp"
  return 0
}

open_ufw_if_present() {
  command -v ufw >/dev/null 2>&1 || return 1
  info "检测到 ufw，放行端口：${SSHD_PORTS[*]}"
  for port in "${SSHD_PORTS[@]}"; do
    [[ "$port" == "22" ]] && { ufw allow OpenSSH || ufw allow 22/tcp || true; } || ufw allow "${port}/tcp" || true
  done
  green "ufw 已添加放行规则（若未启用 ufw，需要手动执行：ufw enable）。"
  return 0
}

open_nft_if_present() {
  command -v nft >/dev/null 2>&1 || return 1
  info "检测到 nftables，尝试放行端口：${SSHD_PORTS[*]}"
  local table="inet" tname="filter" chain="input"
  if ! nft list chain inet filter input >/dev/null 2>&1; then
    if nft list chain ip filter input >/dev/null 2>&1; then table="ip"; tname="filter"; chain="input"
    elif nft list chain ip6 filter input >/dev/null 2>&1; then table="ip6"; tname="filter"; chain="input"
    else yellow "未找到可用的 nft input 链，跳过。"; return 1
    fi
  fi
  local added=0
  for port in "${SSHD_PORTS[@]}"; do
    nft add rule "$table" "$tname" "$chain" tcp dport "$port" ct state new accept 2>/dev/null || \
    nft add rule "$table" "$tname" "$chain" tcp dport "$port" accept 2>/dev/null || true
    added=1
  done
  if [[ -f /etc/nftables.conf && -w /etc/nftables.conf ]]; then nft list ruleset > /etc/nftables.conf || true; fi
  command -v systemctl >/dev/null 2>&1 && { systemctl enable nftables >/dev/null 2>&1 || true; systemctl restart nftables >/dev/null 2>&1 || true; }
  [[ $added -eq 1 ]] && green "nftables 已放行：${SSHD_PORTS[*]}/tcp" || yellow "nftables 放行规则可能已存在或未变更。"
  return 0
}

open_iptables_if_present() {
  command -v iptables >/dev/null 2>&1 || return 1
  info "检测到 iptables，尝试放行端口：${SSHD_PORTS[*]}"
  local changed=0
  for port in "${SSHD_PORTS[@]}"; do
    iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || { iptables -I INPUT -p tcp --dport "$port" -j ACCEPT && changed=1 || true; }
  done
  if command -v iptables-save >/dev/null 2>&1; then
    if [[ -d /etc/iptables && -w /etc/iptables ]]; then iptables-save > /etc/iptables/rules.v4 || true
    elif [[ -d /etc/sysconfig && -w /etc/sysconfig ]]; then iptables-save > /etc/sysconfig/iptables || true
    fi
  fi
  command -v service >/dev/null 2>&1 && service iptables save >/dev/null 2>&1 || true
  [[ $changed -eq 1 ]] && green "iptables 已放行：${SSHD_PORTS[*]}/tcp" || yellow "iptables 放行规则可能已存在或未变更。"
  return 0
}

open_firewall_if_present() {
  open_firewalld_if_present && return 0
  open_ufw_if_present && return 0
  open_nft_if_present && return 0
  open_iptables_if_present && return 0
  yellow "未检测到 firewalld/ufw/nftables/iptables（不安装、不更改防火墙）。"
}

print_summary() {
  local ports_joined; ports_joined="$(printf "%s," "${SSHD_PORTS[@]}")"; ports_joined="${ports_joined%,}"
  local hint="ssh ${USERNAME}@<服务器IP>"
  if [[ ${#SSHD_PORTS[@]} -eq 1 && "${SSHD_PORTS[0]}" != "22" ]]; then
    hint+=" -p ${SSHD_PORTS[0]}"
  elif [[ ${#SSHD_PORTS[@]} -gt 1 ]]; then
    # 多端口时给出首个端口示例
    hint+=" -p ${SSHD_PORTS[0]}"
  fi

  green "\n✅ 完成：创建管理员用户并开通远程访问（跨发行版）"
  echo " 用户名: $USERNAME"
  echo " 密码: (已设置为你提供的值)"
  echo " sudo: 单用户配置（$( [[ $NOPASSWD_SUDO == 1 ]] && echo '免密' || echo '需密码' )，等效 root）"
  [[ -n "$SSH_PUBKEY" ]] && echo " SSH 公钥: 已配置" || echo " SSH 公钥: 未配置"
  echo " sshd: 已确保安装并启动"
  echo " 端口: ${ports_joined}"
  if command -v firewall-cmd >/dev/null 2>&1; then
    echo " 防火墙: firewalld 已放行上述端口"
  elif command -v ufw >/dev/null 2>&1; then
    echo " 防火墙: ufw 已添加放行规则（如未启用需手动：ufw enable）"
  elif command -v nft >/dev/null 2>&1; then
    echo " 防火墙: nftables 已尝试放行（已尽力持久化）"
  elif command -v iptables >/dev/null 2>&1; then
    echo " 防火墙: iptables 已尝试放行（已尽力持久化）"
  else
    echo " 防火墙: 未检测到管理器（未安装、未变更）"
  fi
  echo
  echo "测试："
  echo "  su - $USERNAME"
  echo "  sudo -v      # 若免密则直接通过"
  echo "  sudo id -u && sudo -l"
  echo "  $hint"
}

main() {
  require_root
  detect_os
  ensure_pkg_mgr
  ensure_sudo_installed
  ensure_sshd
  # 解析并缓存端口（供放行和总结输出复用）
  mapfile -t SSHD_PORTS < <(get_sshd_ports)
  create_user
  set_password
  add_to_admin_group
  enable_user_sudo
  setup_ssh_key
  open_firewall_if_present
  print_summary
}

main "$@"
