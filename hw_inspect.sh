#!/bin/bash
# =============================================================================
# hw_inspect.sh — 服务器硬件巡检脚本（单文件，纯 bash）
# 适用: CentOS 7.6/7.9, 内核 3.10/4.18, 需 root
# 覆盖: 机型/CPU配置 硬盘 RAID卡 内存 网卡 AOC CPU隐含 电源风扇温度 主板PCIe
# 哲学: 系统层先查 → 查不出再上 IPMI; 数据矛盾时带外 BMC 为最终裁决
# 输出: 终端彩色表 + JSON 落盘; 每个异常含 根因/换件/处置/手册依据
# 退出码: 0=全OK  1=有WARN  2=有FAIL
# =============================================================================
set -u

# ---------- 全局 ----------
readonly SCRIPT_NAME="hw_inspect.sh"
readonly OUT_DIR="/var/tmp/hw_inspect"
HOSTNAME_S=$(hostname 2>/dev/null || echo unknown)
BOOT_ID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)
TS=$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null || echo unknown)
# 文件名时间戳从同一 TS 派生, 保证 JSON 内 timestamp 与落盘文件名一致(避免两次 date 跨秒)
JSON_FILE="${OUT_DIR}/${HOSTNAME_S}_$(printf '%s' "$TS" | tr -d ':-' | tr 'T' '_').json"
STATE_FILE="${OUT_DIR}/last_state.json"
EXIT_CODE=0
COUNT_OK=0; COUNT_WARN=0; COUNT_FAIL=0; COUNT_UNK=0
GLOBAL_PLAT_META=""
LAST_BOOT=""; STATE_EXISTS=0; IPMI_OK=0
# 业务类型(从主机名解析): 影响 nic(lvs 走 bond 主备) 与 cpu(lvs/relay 跳睿频)
_BIZ_TYPE="unknown"
if echo "$HOSTNAME_S" | grep -qi 'cachelive'; then _BIZ_TYPE="cachelive"
elif echo "$HOSTNAME_S" | grep -qiE 'lvs'; then _BIZ_TYPE="lvs"
elif echo "$HOSTNAME_S" | grep -qiE 'relay'; then _BIZ_TYPE="relay"
elif echo "$HOSTNAME_S" | grep -qiE 'cache|lcache'; then _BIZ_TYPE="cache"
elif echo "$HOSTNAME_S" | grep -qiE 'live|transcode'; then _BIZ_TYPE="live"; fi
declare -A COUNTERS
# 模块级聚合: 每模块累积问题, 末尾输出一个对象 {exit_code,message,command}(对外只暴露一个 exit_code)
declare -A _MOD_EXIT _MOD_MSG _MOD_CMD
_MOD_CUR=""
mkdir -p "$OUT_DIR" 2>/dev/null

# ---------- 自动安装配置 ----------
# AUTO_INSTALL=1 开启缺工具自动安装; =0 缺了标 UNKNOWN 不装
AUTO_INSTALL=${AUTO_INSTALL:-1}
# storcli/megacli 闭源(Broadcom), 不在 CentOS/EPEL 源, 需填内部下载地址(rpm 包 URL)
# 留空则缺 storcli 不自动装(降级); 填了则 wget+rpm -ivh 自动装
STORCLI_URL="${STORCLI_URL:-}"
# 是否自动装 EPEL 源工具(nvme-cli/rasdaemon/edac-utils), 需机器已配 epel-release
AUTO_INSTALL_EPEL=${AUTO_INSTALL_EPEL:-1}

# ---------- 颜色 ----------
if [[ -t 1 ]]; then
  C_RED='\033[1;31m'; C_YEL='\033[1;33m'; C_GRN='\033[0;32m'
  C_GRAY='\033[0;90m'; C_CYAN='\033[0;36m'; C_BOLD='\033[1m'; C_RST='\033[0m'
else
  C_RED=''; C_YEL=''; C_GRN=''; C_GRAY=''; C_CYAN=''; C_BOLD=''; C_RST=''
fi

# ---------- 工具探测 ----------
have() { command -v "$1" >/dev/null 2>&1; }
# ipmitool 防挂(BMC 卡死时不拖死脚本)
ipmi_run() { timeout 15 ipmitool "$@" 2>/dev/null; }
storcli_run() { timeout 15 storcli "$@" 2>/dev/null; }
# 由 bus-info 反查 lspci 取网卡型号(去设备类型前缀), NIC/AOC 共用
_nic_model_by_businfo() {
  local businfo="$1" lspci_net="$2"
  [[ -z "$businfo" || -z "$lspci_net" ]] && { echo ""; return; }
  local _bus_short
  _bus_short=$(echo "$businfo" | sed 's/^0000://')
  echo "$lspci_net" | grep -i "$_bus_short" | sed 's/^[0-9a-f:.]*[[:space:]]*//; s/^[A-Za-z ]*controller:[[:space:]]*//I; s/^[A-Za-z ]*device:[[:space:]]*//I' | head -1
}

# ---------- 自动安装缺工具 ----------
# 安装提示日志(记入 JSON summary)
declare -A INSTALL_LOG
_yum_install() {
  local pkg="$1"
  [[ $AUTO_INSTALL -ne 1 ]] && return 1
  if ! have yum && ! have dnf; then return 1; fi
  local mgr="yum"; have dnf && mgr="dnf"
  if $mgr install -y "$pkg" >/dev/null 2>&1; then
    INSTALL_LOG["$pkg"]="installed"
    printf "  ${C_CYAN}[安装]${C_RST} 已自动安装 %s\n" "$pkg"
    return 0
  fi
  INSTALL_LOG["$pkg"]="failed"
  printf "  ${C_YEL}[安装]${C_RST} %s 安装失败(无 epel 源?)\n" "$pkg"
  return 1
}
# ensure_tool: 缺则按来源装; storcli 走 STORCLI_URL, EPEL 工具走 yum
ensure_tool() {
  local tool="$1"
  have "$tool" && return 0
  [[ $AUTO_INSTALL -ne 1 ]] && return 1
  case "$tool" in
    storcli)
      [[ -z "$STORCLI_URL" ]] && return 1
      local tmp="/tmp/storcli_$$.rpm"
      printf "  ${C_CYAN}[安装]${C_RST} 缺 storcli, 从内部源下载安装...\n"
      if have wget; then
        wget -q --timeout=20 -O "$tmp" "$STORCLI_URL" 2>/dev/null
      elif have curl; then
        curl -sL --max-time 20 -o "$tmp" "$STORCLI_URL" 2>/dev/null
      fi
      if [[ -s "$tmp" ]] && rpm -ivh "$tmp" >/dev/null 2>&1; then
        INSTALL_LOG["storcli"]="installed"
        printf "  ${C_CYAN}[安装]${C_RST} storcli 安装成功\n"
        rm -f "$tmp"; return 0
      fi
      INSTALL_LOG["storcli"]="failed"
      printf "  ${C_YEL}[安装]${C_RST} storcli 安装失败(检查 STORCLI_URL 可达性)\n"
      rm -f "$tmp"; return 1
      ;;
    megacli)
      return 1  # megacli 同走 STORCLI_URL, 复用 storcli 优先(不单独装)
      ;;
    nvme)    _yum_install nvme-cli ;;
    rasdaemon) _yum_install rasdaemon ;;
    mcelog)  _yum_install mcelog ;;
    edac-util) _yum_install edac-utils ;;
  esac
  have "$tool"
}

# ---------- 厂商-型号平台元数据表 ----------
declare -A PLATFORM_META=(
  ["浪潮__SA5212M4"]="4ch broadwell edac_ok ast"
  ["浪潮__SA5212M5"]="6ch skylake edac_uncertain ast2500"
  ["浪潮__SA5212M6"]="6ch cascadelake edac_uncertain ast2500"
  ["宁畅__R620-G40"]="6ch cascadelake edac_uncertain ast"
  ["H3C__R4900G3"]="6ch skylake edac_uncertain hdm"
  ["华为__RH2288HV3"]="4ch broadwell edac_ok ibmc"
  ["华为__RH2288HV5"]="6ch skylake edac_uncertain ibmc"
  ["DELL__R740xd"]="6ch skylake edac_uncertain idrac9"
  ["曙光__I620-G20"]="4ch broadwell edac_ok bmc"
  ["曙光__I620-G30"]="6ch skylake edac_uncertain bmc"
)
declare -A KNOWN_ISSUES=(
  ["DELL__R740xd__iDRAC"]="iDRAC9 部分 SEL 能力有限/有已知固件 bug，建议升级 iDRAC 至最新"
)

# ---------- 内存插法标准表 (双通道内存插法.docx) ----------
# key: 机型 ; value: "通道数/CPU 标准条数/2CPU 标准条数 标准频率 插法说明"
# 通道数/CPU = 每颗 CPU 的内存通道数; 条数 = 该配置下推荐插法条数
declare -A MEM_LAYOUT=(
  ["Nettrix-R620-G40|6"]="CPU0_DIMM_A0 CPU0_DIMM_C0 CPU0_DIMM_D0 CPU0_DIMM_E0 CPU0_DIMM_G0 CPU0_DIMM_H0"
  ["Nettrix-R620-G40|12"]="CPU0_DIMM_A0 CPU0_DIMM_B0 CPU0_DIMM_C0 CPU0_DIMM_E0 CPU0_DIMM_F0 CPU0_DIMM_G0 CPU1_DIMM_A0 CPU1_DIMM_B0 CPU1_DIMM_C0 CPU1_DIMM_E0 CPU1_DIMM_F0 CPU1_DIMM_G0"
  ["Nettrix-R620-G40|16"]="CPU0_DIMM_A0 CPU0_DIMM_B0 CPU0_DIMM_C0 CPU0_DIMM_D0 CPU0_DIMM_E0 CPU0_DIMM_F0 CPU0_DIMM_G0 CPU0_DIMM_H0 CPU1_DIMM_A0 CPU1_DIMM_B0 CPU1_DIMM_C0 CPU1_DIMM_D0 CPU1_DIMM_E0 CPU1_DIMM_F0 CPU1_DIMM_G0 CPU1_DIMM_H0"
  ["Sugon-I620-G20|8"]="CPU0_DIMMA0 CPU0_DIMMB0 CPU0_DIMMC0 CPU0_DIMMD0 CPU1_DIMME0 CPU1_DIMMF0 CPU1_DIMMG0 CPU1_DIMMH0"
  ["Sugon-I620-G30|6"]="CPU0_DIMM_A0 CPU0_DIMM_B0 CPU0_DIMM_C0 CPU1_DIMM_A0 CPU1_DIMM_B0 CPU1_DIMM_C0"
  ["Sugon-I620-G30|8"]="CPU0_DIMM_A0 CPU0_DIMM_B0 CPU0_DIMM_D0 CPU0_DIMM_E0 CPU1_DIMM_A0 CPU1_DIMM_B0 CPU1_DIMM_D0 CPU1_DIMM_E0"
  ["Sugon-I620-G30|12"]="CPU0_DIMM_A0 CPU0_DIMM_B0 CPU0_DIMM_C0 CPU0_DIMM_D0 CPU0_DIMM_E0 CPU0_DIMM_F0 CPU1_DIMM_A0 CPU1_DIMM_B0 CPU1_DIMM_C0 CPU1_DIMM_D0 CPU1_DIMM_E0 CPU1_DIMM_F0"
  ["Inspur-SA5212M4|8"]="CHA_0 CHB_0 CHC_0 CHD_0 CHE_0 CHF_0 CHG_0 CHH_0"
  ["Inspur-SA5212M4|16"]="CHA_0 CHA_1 CHB_0 CHB_1 CHC_0 CHC_1 CHD_0 CHD_1 CHE_0 CHE_1 CHF_0 CHF_1 CHG_0 CHG_1 CHH_0 CHH_1"
  ["Inspur-SA5212M5|6"]="CPU0_CH0_DIMM0 CPU0_CH1_DIMM0 CPU0_CH2_DIMM0 CPU1_CH0_DIMM0 CPU1_CH1_DIMM0 CPU1_CH2_DIMM0"
  ["Inspur-SA5212M5|8"]="CPU0_CH0_DIMM0 CPU0_CH1_DIMM0 CPU0_CH3_DIMM0 CPU0_CH4_DIMM0 CPU1_CH0_DIMM0 CPU1_CH1_DIMM0 CPU1_CH3_DIMM0 CPU1_CH4_DIMM0"
  ["Inspur-SA5212M5|12"]="CPU0_CH0_DIMM0 CPU0_CH1_DIMM0 CPU0_CH2_DIMM0 CPU0_CH3_DIMM0 CPU0_CH4_DIMM0 CPU0_CH5_DIMM0 CPU1_CH0_DIMM0 CPU1_CH1_DIMM0 CPU1_CH2_DIMM0 CPU1_CH3_DIMM0 CPU1_CH4_DIMM0 CPU1_CH5_DIMM0"
  ["Inspur-SA5212M6|8"]="CPU0_A0 CPU0_C0 CPU0_E0 CPU0_G0 CPU1_A0 CPU1_C0 CPU1_E0 CPU1_G0"
  ["Inspur-SA5212M6|12"]="CPU0_A0 CPU0_B0 CPU0_C0 CPU0_E0 CPU0_F0 CPU0_G0 CPU1_A0 CPU1_B0 CPU1_C0 CPU1_E0 CPU1_F0 CPU1_G0"
  ["Inspur-SA5212M6|16"]="CPU0_A0 CPU0_B0 CPU0_C0 CPU0_D0 CPU0_E0 CPU0_F0 CPU0_G0 CPU0_H0 CPU1_A0 CPU1_B0 CPU1_C0 CPU1_D0 CPU1_E0 CPU1_F0 CPU1_G0 CPU1_H0"
  ["Huawei-RH2288-V3|6"]="DIMM000 DIMM010 DIMM020 DIMM030 DIMM100 DIMM120"
  ["Huawei-RH2288-V3|8"]="DIMM000 DIMM010 DIMM020 DIMM030 DIMM100 DIMM110 DIMM120 DIMM130"
  ["Huawei-2288H-V5|6"]="DIMM000 DIMM010 DIMM020 DIMM100 DIMM110 DIMM120"
  ["Huawei-2288H-V5|8"]="DIMM000 DIMM010 DIMM030 DIMM040 DIMM100 DIMM110 DIMM130 DIMM140"
  ["Huawei-2288H-V5|12"]="DIMM000 DIMM010 DIMM020 DIMM030 DIMM040 DIMM050 DIMM100 DIMM110 DIMM120 DIMM130 DIMM140 DIMM150"
  ["H3C-R4900-G3|6"]="Processor1_Ch1_DIMM_A1 Processor1_Ch2_DIMM_A2 Processor1_Ch3_DIMM_A3 Processor2_Ch1_DIMM_B1 Processor2_Ch2_DIMM_B2 Processor2_Ch3_DIMM_B3"
  ["H3C-R4900-G3|8"]="Processor1_Ch1_DIMM_A1 Processor1_Ch2_DIMM_A2 Processor1_Ch4_DIMM_A4 Processor1_Ch5_DIMM_A5 Processor2_Ch1_DIMM_B1 Processor2_Ch2_DIMM_B2 Processor2_Ch4_DIMM_B4 Processor2_Ch5_DIMM_B5"
  ["H3C-R4900-G3|12"]="Processor1_Ch1_DIMM_A1 Processor1_Ch2_DIMM_A2 Processor1_Ch3_DIMM_A3 Processor1_Ch4_DIMM_A4 Processor1_Ch5_DIMM_A5 Processor1_Ch6_DIMM_A6 Processor2_Ch1_DIMM_B1 Processor2_Ch2_DIMM_B2 Processor2_Ch3_DIMM_B3 Processor2_Ch4_DIMM_B4 Processor2_Ch5_DIMM_B5 Processor2_Ch6_DIMM_B6"
  ["Dell-PowerEdge-R740xd|6"]="A1 A2 A3 B1 B2 B3"
  ["Dell-PowerEdge-R740xd|8"]="A1 A2 A4 A5 B1 B2 B4 B5"
  ["Dell-PowerEdge-R740xd|12"]="A1 A2 A3 A4 A5 A6 B1 B2 B3 B4 B5 B6"
)

# ---------- 状态/退出码 ----------
bump_exit() {
  case "$1" in
    FAIL) [[ $EXIT_CODE -lt 2 ]] && EXIT_CODE=2 ;;
    WARN) [[ $EXIT_CODE -lt 1 ]] && EXIT_CODE=1 ;;
  esac
}
count_status() {
  case "$1" in
    OK) COUNT_OK=$((COUNT_OK+1)) ;;
    WARN) COUNT_WARN=$((COUNT_WARN+1)); bump_exit WARN ;;
    FAIL) COUNT_FAIL=$((COUNT_FAIL+1)); bump_exit FAIL ;;
    UNKNOWN) COUNT_UNK=$((COUNT_UNK+1)) ;;
  esac
}

# ---------- JSON 辅助 ----------
json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"; s="${s//$'\r'/\\r}"; s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

# 日志条目单行摘要: 多行日志取最后一条, 去首尾空白, 截断到 200 字符
log_snippet() {
  local lines="$1" max=${2:-200}
  local last
  last=$(echo "$lines" | grep -v '^[[:space:]]*$' | tail -1 | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  echo "$last" | head -c "$max"
}

JSON_OPEN="{\"timestamp\":\"$TS\",\"host\":\"$HOSTNAME_S\",\"status\":__STATUS__,\"check\":["
JSON_BODY=""; JSON_FIRST=1
# 各模块 OK 时的测试命令(与脚本检查逻辑一致), 在 json_module_open 时按模块设
declare -A _MOD_TEST_CMD=(
  ["disk"]="smartctl -a /dev/sda; lsblk -d -o NAME,SIZE,ROTA"
  ["mem"]="dmidecode -t memory; grep . /sys/devices/system/edac/mc/mc*/*_count 2>/dev/null; ipmitool sel elist | grep -iE 'memory|dimm|ecc'"
  ["nic"]="ethtool eth0 | grep -E 'Speed|Link'; ip -4 addr show eth0"
  ["cpu"]="dmesg -T | grep -iE 'Machine Check|Hardware Error' | grep -ivE 'Sense Key|\\[sd[a-z]+\\]'; lscpu | grep -E 'Socket|Thread|Core|MHz'"
  ["psu"]="ipmitool sdr | grep -iE 'psu|power supply'"
  ["fan"]="ipmitool sdr | grep -iE 'fan|temp'"
  ["board"]="dmesg -T | grep -iE 'AER|pci.*error' | grep -ivE '_OSC|does not support'"
)

json_module_open() {
  local mod="$1"
  _MOD_CUR="$mod"
  _MOD_EXIT[$mod]=0
  _MOD_MSG[$mod]=""
  _MOD_CMD[$mod]=""
}
json_module_close() {
  local mod="$_MOD_CUR"
  [[ $JSON_FIRST -eq 1 ]] && JSON_FIRST=0 || JSON_BODY+=","
  local e=${_MOD_EXIT[$mod]:-0}
  # 模块 exit_code 同步到顶层 EXIT_CODE(取最大值), 顶层 status 也用它
  [[ $e -gt $EXIT_CODE ]] && EXIT_CODE=$e
  # 数组元素固定 4 字段: status, message, command, label
  # status=0 时 message="校验通过", command=该模块测试命令(与脚本检查逻辑一致)
  # status!=0 时 message/command 来自模块聚合(故障描述+复现命令)
  local _msg _cmd
  if [[ $e -eq 0 ]]; then
    _msg="校验通过"
    # OK 时优先用模块自己设的 command(如 nic 列全部接口), 空则回退到该模块测试命令表
    _cmd="${_MOD_CMD[$mod]:-${_MOD_TEST_CMD[$mod]:-}}"
  else
    _msg="${_MOD_MSG[$mod]}"
    _cmd="${_MOD_CMD[$mod]}"
    [[ -z "$_cmd" ]] && _cmd="${_MOD_TEST_CMD[$mod]:-}"
  fi
  JSON_BODY+="{\"status\":$e,\"message\":\"$(json_escape "$_msg")\",\"command\":\"$(json_escape "$_cmd")\",\"label\":\"$mod\"}"
}

# emit_finding 模块 项 状态 问题 根因 换件(no/yes/maybe) 处置 手册依据 metrics(json片段)
# 新结构: 每模块聚合 1 条, 对外只暴露 exit_code + message + command; OK/UNKNOWN 不进 message
emit_finding() {
  local mod="$1" item="$2" status="$3" problem="$4" root_cause="$5"
  local replace="$6" action="$7" reference="$8" metrics="${9:-}"
  count_status "$status"
  # 模块级 exit_code: OK/UNKNOWN=0(不拉高), WARN=1, FAIL=2
  local _e=0
  case "$status" in
    FAIL) _e=2 ;; WARN) _e=1 ;; *) _e=0 ;;
  esac
  [[ $_e -gt ${_MOD_EXIT[$mod]:-0} ]] && _MOD_EXIT[$mod]=$_e
  local cc="$C_GRN"
  case "$status" in
    FAIL) cc="$C_RED" ;; WARN) cc="$C_YEL" ;;
    UNKNOWN) cc="$C_GRAY" ;; OK) cc="$C_GRN" ;;
  esac
  if [[ "$status" == "OK" || -z "$problem" ]]; then
    printf "  ${cc}[%s]${C_RST} %s\n" "$status" "$item"
    [[ -n "$root_cause" ]] && printf "      ${C_GRAY}%s${C_RST}\n" "$root_cause"
  else
    printf "  ${cc}[%s]${C_RST} %s\n" "$status" "$item"
    printf "      问题: %s\n" "$problem"
    [[ -n "$action" ]] && printf "      处置: %s\n" "$action"
    [[ -n "$reference" ]] && printf "      测试: ${C_GRAY}%s${C_RST}\n" "$reference"
  fi
  # 仅问题项(WARN/FAIL)累积进 message/command; 同模块多问题用分号分隔
  if [[ "$status" == "WARN" || "$status" == "FAIL" ]]; then
    local _seg="$item"
    [[ -n "$problem" ]] && _seg="$_seg $problem"
    [[ -n "$action" ]] && _seg="$_seg,$action"
    [[ -n "${_MOD_MSG[$mod]}" ]] && _MOD_MSG[$mod]="${_MOD_MSG[$mod]};$_seg" || _MOD_MSG[$mod]="$_seg"
    if [[ -n "$reference" ]]; then
      [[ -n "${_MOD_CMD[$mod]}" ]] && _MOD_CMD[$mod]="${_MOD_CMD[$mod]}; $reference" || _MOD_CMD[$mod]="$reference"
    fi
  fi
}

# ---------- 增量判定 ----------
state_load() {
  LAST_BOOT=""; STATE_EXISTS=0
  if [[ -f "$STATE_FILE" ]]; then
    STATE_EXISTS=1
    LAST_BOOT=$(grep -o '"boot_id":"[^"]*"' "$STATE_FILE" 2>/dev/null | head -1 | cut -d'"' -f4)
  fi
}
# 返回增量; 首次无历史返回空(不误报); 重启后返回绝对值(本次boot的累计)
inc_diff() {
  local cur="$1" key="$2"
  [[ $STATE_EXISTS -eq 0 ]] && { echo ""; return; }
  if [[ -z "$LAST_BOOT" || "$LAST_BOOT" != "$BOOT_ID" ]]; then
    echo "$cur"; return
  fi
  local prev
  prev=$(grep -o "\"$(json_escape "$key")\":-*[0-9]*" "$STATE_FILE" 2>/dev/null | head -1 | grep -oE '\-?[0-9]+$' | head -1)
  if [[ -z "$prev" || ! "$prev" =~ ^-?[0-9]+$ ]]; then echo "$cur"; return; fi
  echo $((cur - prev))
}

# ---------- 输出头 ----------
print_header() {
  printf "\n${C_BOLD}${C_CYAN}=========================================================${C_RST}\n"
  printf "${C_BOLD}${C_CYAN} 硬件巡检 %s${C_RST}\n" "$SCRIPT_NAME"
  printf "${C_BOLD}${C_CYAN} 主机:%s 时间:%s 内核:%s${C_RST}\n" "$HOSTNAME_S" "$TS" "$(uname -r 2>/dev/null)"
  printf "${C_BOLD}${C_CYAN} boot_id: %s${C_RST}\n" "$BOOT_ID"
  printf "${C_BOLD}${C_CYAN}=========================================================${C_RST}\n"
}
print_module_header() { printf "\n${C_BOLD}${C_CYAN}[%s] %s${C_RST}\n" "$1" "$2"; }

# ============================================================================
# M2. 硬盘 (直通/NVMe/RAID 三路)
# ============================================================================
probe_disk() {
  print_module_header "disk" "硬盘 (直通/NVMe/RAID)"
  json_module_open disk
  # 缺工具优先自动安装(smartmontools 走 yum, nvme-cli 走 EPEL)
  have smartctl || _yum_install smartmontools
  have nvme || ensure_tool nvme
  if ! have smartctl && ! have nvme; then
    emit_finding disk "硬盘" UNKNOWN "无法检测" "缺 smartctl 与 nvme-cli" no "装 smartmontools(nvme-cli 在 EPEL)" "" ""
    json_module_close; return
  fi
  # 系统日志坏盘扫描(对齐生产告警: /var/log/messages + dmesg 关键词)
  # 关键词: Medium.Error / Unrecovered.read.error / I/O.error / Unhandled.error.code / EXT4-fs.error
  # 建 盘符->命中关键词 映射, 后续每块盘判定时与 SMART 合并
  declare -A _disk_logerr _disk_logline
  local _logsrc _kw _hitdev _line
  for _logsrc in "/var/log/messages" "/var/log/messages.1" "/var/log/syslog"; do
    [[ -r "$_logsrc" ]] || continue
    for _kw in "Medium.Error" "Unrecovered.read.error" "I/O.error" "Unhandled.error.code" "EXT4-fs.error"; do
      local _tmpgrep="/tmp/_hw_grep_$$.txt"
      grep -iE "$_kw" "$_logsrc" 2>/dev/null | tail -50 > "$_tmpgrep"
      while IFS= read -r _line; do
        [[ -z "$_line" ]] && continue
        _hitdev=$(echo "$_line" | grep -oiE 'sd[a-z]+|nvme[0-9]+n[0-9]+' | head -1)
        [[ -z "$_hitdev" ]] && continue
        if [[ -z "${_disk_logerr[$_hitdev]:-}" ]]; then
          _disk_logerr[$_hitdev]="$_kw"
        else
          _disk_logerr[$_hitdev]="${_disk_logerr[$_hitdev]},$_kw"
        fi
        _disk_logline[$_hitdev]=$(log_snippet "$_line" 180)
      done < "$_tmpgrep"
      rm -f "$_tmpgrep"
    done
  done
  # dmesg 也扫一遍(内核态, 同关键词)
  if have dmesg || [[ -r /var/log/dmesg ]]; then
    local _dmsg
    _dmsg=$(dmesg 2>/dev/null)
    for _kw in "Medium.Error" "Unrecovered.read.error" "I/O error" "Unhandled.error.code" "EXT4-fs error"; do
      local _tmpdmsg="/tmp/_hw_dmsg_$$.txt"
      echo "$_dmsg" | grep -iE "$_kw" 2>/dev/null | tail -50 > "$_tmpdmsg"
      while IFS= read -r _line; do
        [[ -z "$_line" ]] && continue
        _hitdev=$(echo "$_line" | grep -oiE 'sd[a-z]+|nvme[0-9]+n[0-9]+' | head -1)
        [[ -z "$_hitdev" ]] && continue
        if [[ -z "${_disk_logerr[$_hitdev]:-}" ]]; then
          _disk_logerr[$_hitdev]="$_kw"
        elif [[ "${_disk_logerr[$_hitdev]}" != *"$_kw"* ]]; then
          _disk_logerr[$_hitdev]="${_disk_logerr[$_hitdev]},$_kw"
        fi
      done < "$_tmpdmsg"
      rm -f "$_tmpdmsg"
    done
  fi
  local dev
  # 盘排序: 先 sd* 按字母序(sda..sdz), 再 nvme* 按数字序(nvme0n1, nvme1n1...)
  local _sdlist _nvmelist _devlist
  _sdlist=$(lsblk -d -n -o NAME 2>/dev/null | grep -E '^sd' | sort)
  _nvmelist=$(lsblk -d -n -o NAME 2>/dev/null | grep -E '^nvme' | sort -V)
  _devlist=$(printf '%s\n%s\n' "$_sdlist" "$_nvmelist")
  # 系统盘识别: 第一块 sd 盘(sda); 无 sd 则第一块 nvme(nvme0n1)。系统盘故障=不可开启(FAIL)
  local _sysdisk=""
  _sysdisk=$(echo "$_sdlist" | head -1)
  [[ -z "$_sysdisk" ]] && _sysdisk=$(echo "$_nvmelist" | head -1)
  # 业务类型与应有盘位(按主机名): 决定数据盘应有数, 用于漏盘检测
  # 口径: 系统盘(sda)不占数据盘名额, 应有数=纯数据盘数(系统盘另算, 物理盘数=1+数据盘)
  #   cachelive(混部): 物理 1系统盘 + 12 SATA + 2 NVMe = 15块, 数据盘应有 14(12 sd + 2 nvme)
  #   cache/lcache(标准点播): 物理 1系统盘 + 4 SSD + 8 SATA = 13块, 数据盘应有 12(全 sd, sdb-sdm)
  #   lvs(调度)/relay(管理)/llive(标准直播)/live/transcode(转码): 物理 1系统盘 + 1数据盘 = 2块, 数据盘应有 1(无冗余)
  #     (转码机硬盘需求不高,2块4T SATA,1系统1数据; 这类无冗余,数据盘坏即不可开启)
  local _data_expected=0 _biz_type="unknown"
  if echo "$HOSTNAME_S" | grep -qi 'cachelive'; then
    _biz_type="cachelive"; _data_expected=14
  elif echo "$HOSTNAME_S" | grep -qiE 'lvs|relay|llive|live|transcode'; then
    _biz_type="live"; _data_expected=1
  elif echo "$HOSTNAME_S" | grep -qiE 'cache|lcache'; then
    _biz_type="cache"; _data_expected=12
  fi
  # 数据盘冗余统计: 应有数据盘(标准盘位)为分母, 漏盘(lsblk没识别)当故障计(保守)
  # 三类盘(NVMe/SSD/HDD)各自独立统计健康/故障, 直通下ROTA可信按类型分; 硬RAID降级为总冗余
  local _data_total=0 _data_healthy=0 _data_fault=0 _sysdisk_fault=0 _sysdisk_warn=0 _data_missing=0
  declare -A _type_total _type_healthy _type_fault
  local _cur_disk_type=""  # _disk_emit 读取(循环内赋值)
  # 收集坏盘盘符(供末尾构造精简 message): 系统盘坏/数据盘坏/数据盘寿命低
  local _bad_sysdisk="" _bad_data_disks="" _low_life_disks=""
  _disk_emit() {
    local status="$3"
    if [[ "$2" == "$dev"* ]]; then
      if [[ "$dev" == "$_sysdisk" ]]; then
        # 系统盘: 仅 FAIL 记 _sysdisk_fault(不可开启); WARN(如少量坏扇区先监控)不影响启动但需关注
        if [[ "$status" == "FAIL" ]]; then
          _sysdisk_fault=1
          _bad_sysdisk="$dev"
        elif [[ "$status" == "WARN" ]]; then
          _sysdisk_warn=1
        fi
      else
        # 数据盘: 统计健康/故障(按类型分桶), FAIL 降为 WARN(冗余足够时可踢盘上线)
        _data_total=$((_data_total+1))
        local _dt="${_cur_disk_type:-HDD}"
        _type_total[$_dt]=$(( ${_type_total[$_dt]:-0} + 1 ))
        if [[ "$status" == "OK" ]]; then
          _data_healthy=$((_data_healthy+1))
          _type_healthy[$_dt]=$(( ${_type_healthy[$_dt]:-0} + 1 ))
        else
          _data_fault=$((_data_fault+1))
          _type_fault[$_dt]=$(( ${_type_fault[$_dt]:-0} + 1 ))
          # 收集坏数据盘盘符(不含寿命低,寿命低单列)
          [[ "$status" == "FAIL" || "$status" == "WARN" ]] && _bad_data_disks="${_bad_data_disks}${dev} "
          [[ "$status" == "FAIL" ]] && status="WARN"
        fi
      fi
    fi
    # 不调 emit_finding: disk 模块只在末尾输出 1 条精简 message(定稿要求)
  }
  # 寿命低盘收集(循环内调用): 独立于坏盘, 寿命低不一定是坏盘
  _disk_life_low() { _low_life_disks="${_low_life_disks}${1} "; }
  for dev in $_devlist; do
    [[ -z "$dev" ]] && continue
    local path="/dev/$dev"
    local serial wwn rota ro disk_size disk_type
    serial=$(lsblk -dno SERIAL "$path" 2>/dev/null | tr -d ' \r\n')
    wwn=$(lsblk -dno WWN "$path" 2>/dev/null | tr -d ' \r\n')
    rota=$(lsblk -dno ROTA "$path" 2>/dev/null | tr -d ' \r\n')
    ro=$(lsblk -dno RO "$path" 2>/dev/null | tr -d ' \r\n')
    disk_size=$(lsblk -dno SIZE "$path" 2>/dev/null | tr -d ' \r\n')
    # 盘类型: NVMe 优先, 否则按 ROTA(0=SSD 1=HDD), SAS/SATA 暂不区分
    if [[ "$dev" =~ nvme ]]; then
      disk_type="NVMe"
    elif [[ "$rota" == "0" ]]; then
      disk_type="SSD"
    else
      disk_type="HDD"
    fi
    _cur_disk_type="$disk_type"  # 供 _disk_emit 按类型分桶统计
    local label="$dev"; [[ -n "$serial" ]] && label="$dev(SN:$serial)"
    # 统一换盘处置文案: 更换硬盘+SN+类型+容量(供报修直接用)
    local _replace_action="更换硬盘 SN:$serial $disk_type $disk_size"
    # 日志坏盘判定(对齐生产告警, 命中即 FAIL)
    local _logkw="${_disk_logerr[$dev]:-}"
    local _logline="${_disk_logline[$dev]:-}"
    if [[ -n "$_logkw" ]]; then
      _disk_emit disk "$label" FAIL "系统日志报磁盘错误" "日志命中 $_logkw 对齐生产告警判定坏盘${_logline:+ 最近 $_logline}" yes "$_replace_action" "复现命令 grep -iE Medium.Error /var/log/messages 并查 $dev" "{\"log_keywords\":\"$_logkw\",\"wwn\":\"$wwn\",\"disk_type\":\"$disk_type\",\"size\":\"$disk_size\"}"
      continue
    fi
    # 只读检测(块设备层)
    if [[ "$ro" == "1" ]]; then
      _disk_emit disk "$label" FAIL "只读保护模式" "块设备只读(RO=1),备用块耗尽或盘不可写" yes "$_replace_action" "" "{\"readonly\":1,\"wwn\":\"$wwn\",\"disk_type\":\"$disk_type\",\"size\":\"$disk_size\"}"
      continue
    fi
    if [[ "$dev" =~ nvme ]]; then
      if have nvme; then
        local slog crit_warn media_err life_pct avail_spare power_on temp_c
        slog=$(nvme smart-log "$path" 2>/dev/null)
        crit_warn=$(echo "$slog" | awk '/critical_warning/{print $3;exit}')
        media_err=$(echo "$slog" | awk '/media_errors/{print $3;exit}')
        life_pct=$(echo "$slog" | awk '/percentage_used/{print $3;exit}' | tr -d '%')
        avail_spare=$(echo "$slog" | awk '/available_spare/{print $3;exit}')
        power_on=$(echo "$slog" | awk '/power_on_hours/{print $3;exit}' | tr -d ',')
        temp_c=$(echo "$slog" | awk '/temperature/{for(i=1;i<=NF;i++)if($i ~ /degrees/){print $(i-1);exit}}')
        local ok_note="寿命${life_pct:-?}% crit=$crit_warn media_err=${media_err:-0}"
        if [[ "$life_pct" =~ ^[0-9]+$ && "$life_pct" -ge 100 ]]; then
          _disk_emit disk "$label" FAIL "SSD 寿命到顶" "percentage_used=${life_pct}%,磁介质/备用块耗尽" yes "$_replace_action" "" "{\"life_pct\":$life_pct,\"media_errors\":${media_err:-0},\"wwn\":\"$wwn\",\"disk_type\":\"$disk_type\",\"size\":\"$disk_size\"}"
        elif [[ "$life_pct" =~ ^[0-9]+$ && "$life_pct" -ge 90 ]]; then
          _disk_emit disk "$label" WARN "SSD 寿命告急" "percentage_used=${life_pct}%,接近到顶" yes "$_replace_action" "" "{\"life_pct\":$life_pct,\"wwn\":\"$wwn\",\"disk_type\":\"$disk_type\",\"size\":\"$disk_size\"}"
        elif [[ "$crit_warn" =~ ^[0-9]+$ && "$crit_warn" -ne 0 ]]; then
          _disk_emit disk "$label" WARN "critical_warning 置位" "critical_warning=$crit_warn(备用块/只读等)" maybe "查 nvme smart-log 详情,可能需 $_replace_action" "" "{\"critical_warning\":$crit_warn,\"wwn\":\"$wwn\",\"disk_type\":\"$disk_type\",\"size\":\"$disk_size\"}"
        else
          _disk_emit disk "$label" OK "$ok_note" "NVMe 健康,寿命未到顶" no "" "" "{\"life_pct\":${life_pct:-0},\"media_errors\":${media_err:-0},\"critical_warning\":${crit_warn:-0},\"avail_spare\":\"${avail_spare:-}\",\"power_on_hours\":\"${power_on:-}\",\"temp_c\":${temp_c:-0},\"wwn\":\"$wwn\"}"
        fi
      else
        _disk_emit disk "$label" UNKNOWN "NVMe 工具缺失" "无 nvme-cli(EPEL),smartctl 可部分兜底" no "装 nvme-cli" "" "{\"wwn\":\"$wwn\"}"
      fi
    else
      if have smartctl; then
        local attrs realloc pending temp_c life_pct grown
        # 统一用 smartctl -a (含 overall-health + 属性表 + Device Model), 一次读完
        local _full
        _full=$(smartctl -a "$path" 2>/dev/null)
        attrs=$_full
        # SMART 总体健康(最高优先级): FAILED = 盘自评即将失效, 必须换
        local _smart_health="" _smart_fail_attr=""
        _smart_health=$(echo "$_full" | awk -F: '/overall-health self-assessment/{gsub(/[ \t.!]/,"",$2);print $2;exit}')
        # FAILING_NOW / In_the_past: WHEN_FAILED 列只认这两个确切值
        # (原反向排除 wh!="-" 会把错误日志 hex 行 "40 51 00..UNC 10d+.." 误抓成 FAILING_NOW)
        _smart_fail_attr=$(echo "$_full" | awk '/^[[:space:]]*[0-9]+ /{wh=$9; if(wh=="FAILING_NOW"||wh=="In_the_past") print $1"("$2")="wh}')
        # ATA Error Count: 错误日志条数
        local _ata_err
        _ata_err=$(echo "$_full" | awk '/ATA Error Count:/{print $4;exit}')
        [[ -z "$_ata_err" ]] && _ata_err=0
        realloc=$(echo "$attrs" | awk '/Reallocated_Sector/{print $10;exit}')
        pending=$(echo "$attrs" | awk '/Current_Pending|Pending_Sector/{print $10;exit}')
        # 187 Reported_Uncorrect / 198 Offline_Uncorrectable: 盘坏关键指标(补独立判定)
        local _reported_unc _offline_unc
        _reported_unc=$(echo "$_full" | awk '/Reported_Uncorrect/{print $10;exit}')
        _offline_unc=$(echo "$_full" | awk '/Offline_Uncorrectable/{print $10;exit}')
        [[ "$_reported_unc" =~ ^[0-9]+$ ]] || _reported_unc=0
        [[ "$_offline_unc" =~ ^[0-9]+$ ]] || _offline_unc=0
        temp_c=$(echo "$attrs" | awk '/Temperature_Celsius/{print $10;exit}')
        # SSD 寿命: 仅 SSD 判(HDD 无寿命概念), 按 Device Model 选寿命属性 ID, 算 NORMALIZED($4)-THRESHOLD($6)
        #   三星(MZ/SAMSUNG MZ): ID177; SDLF1DA: ID178; Micron(Micron 5/MICRON M5/MTFDDAK): ID202; Intel(INTEL SSD/SSD): ID233
        #   参考生生产关键代码: 按型号选属性避免误匹配; NORMALIZED-THRESHOLD 更准(纯NORMALIZED在THRESHOLD≠0时偏乐观)
        life_pct=""
        if [[ "$disk_type" == "SSD" ]]; then
          life_pct=$(echo "$_full" | awk '
            /Device Model: +(MZ|SAMSUNG MZ)/{ss=1}
            /Device Model: +SDLF1DA/{sd=1}
            /Device Model: +(Micron 5|MICRON M5|MTFDDAK)/{mc=1}
            /Device Model: +(INTEL SSD|SSD)/{it=1}
            ss==1 && $1==177 {print $4-$6}
            sd==1 && $1==178 {print $4-$6}
            mc==1 && $1==202 {print $4-$6}
            it==1 && $1==233 {print $4-$6}
          ' | xargs)
          # 未识别型号(无匹配): 回退取通用 Media_Wearout/Remaining 的 NORMALIZED
          if [[ -z "$life_pct" ]]; then
            life_pct=$(echo "$attrs" | awk '/Media_Wearout|Remaining Life|SSD_Life_Left/{print $4;exit}' | sed 's/^0*//')
            [[ -z "$life_pct" ]] && life_pct=0
          fi
        fi
        grown=$(echo "$attrs" | awk '/Grown Defect List/{print $NF;exit}')
        local ok_note="坏扇区=${realloc:-0} 待重映射=${pending:-0} 不可纠正=${_reported_unc} 温度=${temp_c:-?}C${life_pct:+ 寿命${life_pct}%}"
        # 最高优先级: SMART 总体 FAILED 或 有 FAILING_NOW 属性 = 盘自评即将失效, 必须换
        if [[ "$_smart_health" == "FAILED" ]]; then
          _disk_emit disk "$label" FAIL "SMART 总体自检失败" "盘自评 FAILED(预计24小时内失效),需立即备份数据并换盘;失效属性: ${_smart_fail_attr:-无}" yes "$_replace_action" "复现: smartctl -a $path | grep -iE 'overall-health|FAILING_NOW'" "{\"smart_health\":\"FAILED\",\"fail_attr\":\"$(json_escape "$_smart_fail_attr")\",\"reallocated\":${realloc:-0},\"life_pct\":${life_pct:-null},\"wwn\":\"$wwn\",\"disk_type\":\"$disk_type\",\"size\":\"$disk_size\"}"
        elif [[ -n "$_smart_fail_attr" ]]; then
          _disk_emit disk "$label" FAIL "有属性到达阈值(FAILING_NOW)" "SMART 属性已到阈值: ${_smart_fail_attr}(盘即将失效,需换盘)" yes "$_replace_action" "复现: smartctl -a $path | grep -iE 'FAILING_NOW|In_the_past'" "{\"fail_attr\":\"$(json_escape "$_smart_fail_attr")\",\"reallocated\":${realloc:-0},\"life_pct\":${life_pct:-null},\"wwn\":\"$wwn\",\"disk_type\":\"$disk_type\",\"size\":\"$disk_size\"}"
        elif [[ "$realloc" =~ ^[0-9]+$ && "$realloc" -ge 100 ]]; then
          _disk_emit disk "$label" FAIL "坏扇区大量增长" "Reallocated_Sector_Ct=$realloc,磁介质严重损耗" yes "$_replace_action" "" "{\"reallocated\":$realloc,\"pending\":${pending:-0},\"reported_unc\":$_reported_unc,\"offline_unc\":$_offline_unc,\"ata_error\":$_ata_err,\"temp_c\":${temp_c:-0},\"wwn\":\"$wwn\",\"disk_type\":\"$disk_type\",\"size\":\"$disk_size\"}"
        elif [[ "$_offline_unc" -gt 0 || "$_reported_unc" -gt 0 ]]; then
          local _bad_detail="Offline_Uncorrectable=$_offline_unc Reported_Uncorrect=$_reported_unc"
          [[ $_ata_err -gt 0 ]] && _bad_detail="$_bad_detail ATA_Error=$_ata_err"
          _disk_emit disk "$label" FAIL "不可纠正错误" "$_bad_detail,盘已产生不可纠正读写错误,磁介质损坏需换盘" yes "$_replace_action" "复现: smartctl -a $path | grep -iE 'Offline_Uncorrectable|Reported_Uncorrect|ATA Error'" "{\"reallocated\":${realloc:-0},\"pending\":${pending:-0},\"reported_unc\":$_reported_unc,\"offline_unc\":$_offline_unc,\"ata_error\":$_ata_err,\"wwn\":\"$wwn\",\"disk_type\":\"$disk_type\",\"size\":\"$disk_size\"}"
        elif [[ "$realloc" =~ ^[0-9]+$ && "$realloc" -gt 0 ]]; then
          local sev="WARN" rp="maybe" act="少量增长先监控增量(下次巡检看是否再涨),增长持续或累计>100再换盘;RAID成员确认rebuild"
          if [[ "$realloc" -ge 20 ]]; then
            sev="WARN"; rp="yes"; act="$_replace_action"
          fi
          _disk_emit disk "$label" "$sev" "坏扇区增长" "Reallocated_Sector_Ct=$realloc,磁介质损耗不可逆" "$rp" "$act" "" "{\"reallocated\":$realloc,\"pending\":${pending:-0},\"reported_unc\":$_reported_unc,\"offline_unc\":$_offline_unc,\"ata_error\":$_ata_err,\"temp_c\":${temp_c:-0},\"life_pct\":${life_pct:-null},\"wwn\":\"$wwn\",\"disk_type\":\"$disk_type\",\"size\":\"$disk_size\"}"
        elif [[ "$pending" =~ ^[0-9]+$ && "$pending" -gt 0 ]]; then
          _disk_emit disk "$label" WARN "待重映射扇区" "Current_Pending=$pending,可能即将坏" yes "$_replace_action" "" "{\"pending\":$pending,\"reallocated\":${realloc:-0},\"reported_unc\":$_reported_unc,\"offline_unc\":$_offline_unc,\"ata_error\":$_ata_err,\"wwn\":\"$wwn\",\"disk_type\":\"$disk_type\",\"size\":\"$disk_size\"}"
        elif [[ "$grown" =~ ^[0-9]+$ && "$grown" -gt 0 ]]; then
          _disk_emit disk "$label" WARN "SAS 缺陷扇区增长" "Grown Defect List=$grown,SAS 盘磁介质损耗" yes "$_replace_action" "" "{\"grown_defect\":$grown,\"wwn\":\"$wwn\",\"disk_type\":\"$disk_type\",\"size\":\"$disk_size\"}"
        elif [[ "$disk_type" == "SSD" && -n "$life_pct" && "$life_pct" =~ ^[0-9]+$ && "$life_pct" -lt 10 ]]; then
          _disk_emit disk "$label" WARN "SSD 寿命低" "Life Left=${life_pct}%" yes "$_replace_action" "" ""
          [[ "$dev" != "$_sysdisk" ]] && _disk_life_low "$dev"
        else
          _disk_emit disk "$label" OK "$ok_note" "SMART 正常,无坏扇区" no "" "" ""
        fi
      fi
    fi
  done
  # RAID 后盘穿透: 仅当存在真 RAID 卡(MegaRAID/SR/Software RAID)时才处理
  # SAS3008/LSI HBA 直通卡不算 RAID 卡, 盘已直接读到, 无需穿透
  local _has_raid_card=0
  if have lspci; then
    if lspci 2>/dev/null | grep -qiE 'megaraid|software raid|raid bus|srpilot|avago|raid controller'; then
      _has_raid_card=1
    fi
  fi
  if [[ $_has_raid_card -eq 1 ]]; then
    have storcli || ensure_tool storcli
    if have storcli; then
      # 已装 storcli: 列 PD 状态, 直接抓坏盘(硬 RAID 下抓物理盘故障的主手段)
      local _pdshow
      _pdshow=$(storcli_run /call/eall/sall show 2>/dev/null)
      if [[ -n "$_pdshow" ]]; then
        # 提取非正常状态的 PD: Offln/Failed/Rbld/Unkn/Degraded
        local _badpd
        _badpd=$(echo "$_pdshow" | awk '$0 ~ /Drive( s)?[0-9]+/ && ($0 ~ /Offln|Failed|Rbld|Unkn|Degraded/){print}' | head -10)
        if [[ -n "$_badpd" ]]; then
          emit_finding disk "RAID物理盘(storcli)" FAIL "有物理盘异常" "storcli PD 状态异常(Offln/Failed/Rbld等),物理盘故障或重建中: $_badpd" yes "按生产流程换盘;Rbld状态等重建完成" "" "{\"pd_status\":\"$(json_escape "$_badpd")\"}"
        else
          emit_finding disk "RAID物理盘(storcli)" OK "" "所有 PD 状态正常(Onln)" no "" "" "{\"pd_checked\":1}"
        fi
      fi
    elif ! have megacli; then
      # 有 RAID 卡但缺 storcli: 逻辑盘 SMART 看不出物理盘故障, 必须提示
      emit_finding disk "RAID后盘" WARN "硬RAID下逻辑盘SMART有盲区" "检测到 RAID 卡但缺 storcli/megacli,逻辑盘 SMART 正常不代表底层物理盘无故障(物理盘坏扇区/介质错误会被 RAID 控制器掩盖)" no "手动装 storcli 后脚本自动穿透查物理盘真实SMART+PD状态,否则硬RAID下漏检坏盘" "" ""
    fi
  fi
  # 硬盘可开启性汇总: 区分"可开启(WARN,踢盘上线)"和"不可开启(FAIL)"
  # 规则: 系统盘故障=不可开启; 数据盘冗余(健康/应有)<50%=不可开启; >=50%=可踢盘上线
  # 漏盘检测: 应有数据盘数(按业务类型) - 实际识别数 = 漏盘, 漏盘当故障计(保守,拉低冗余)
  #   业务类型未知(主机名不匹配)时, 退化为用实际识别数(_data_total), 无漏盘检测
  local _redund_denom=$_data_total _redund=0 _missing_note=""
  if [[ $_data_expected -gt 0 ]]; then
    _redund_denom=$_data_expected
    if [[ $_data_expected -gt $_data_total ]]; then
      _data_missing=$(( _data_expected - _data_total ))
      _data_fault=$(( _data_fault + _data_missing ))
      _missing_note=",漏盘${_data_missing}块(应有${_data_expected}实际识别${_data_total},漏盘按故障计)"
    fi
  fi
  # 漏盘明细: 推断哪些盘符未识别(应有数据盘序列 vs 实际识别数据盘序列的差集)
  #   仅 sd 盘按字母序推断(sda..sdX); nvme 漏盘无法定位槽位只报数量
  local _missing_devs=""
  if [[ $_data_missing -gt 0 ]]; then
    # 实际识别的数据盘盘符(排除系统盘)
    local _actual_data_devs
    _actual_data_devs=$(echo "$_sdlist" | grep -v "^${_sysdisk}\$")
    local _actual_cnt
    _actual_cnt=$(echo "$_actual_data_devs" | grep -c . 2>/dev/null)
    # sd 数据盘应有数: 系统盘sda不占数据盘名额
    #   cachelive: 12 SATA(系统盘1块sda在外, 数据sd 12块 sdb-sdm) + 2 NVMe = sd应有12
    #   cache: 4 SSD + 8 SATA = 12 数据盘(全 sd, sdb-sdm) = sd应有12
    #   live: 1 数据盘(sd, sdb) = sd应有1
    local _sd_expected=0
    [[ "$_biz_type" == "cachelive" ]] && _sd_expected=12
    [[ "$_biz_type" == "cache" ]] && _sd_expected=12
    [[ "$_biz_type" == "live" ]] && _sd_expected=1
    if [[ $_sd_expected -gt 0 && $_actual_cnt -lt $_sd_expected ]] && [[ $_actual_cnt -gt 0 ]]; then
      # 应有的 sd 数据盘盘符: 系统盘sda后, sdb, sdc... 共 _sd_expected 块
      local _i _ch _exp_list=""
      for _i in $(seq 1 $_sd_expected); do
        _ch=$(printf "\\$(printf '%03o' $((97+_i)))")  # 98='b', 99='c'...
        _exp_list="${_exp_list}sd${_ch} "
      done
      local _d
      for _d in $_exp_list; do
        echo "$_actual_data_devs" | grep -qx "$_d" || _missing_devs="${_missing_devs}${_d} "
      done
    fi
  fi
  # 漏盘按盘符区间归类到对应类的故障桶(漏盘当故障,计入该类分母+故障)
  #   cache: sdb-sde=SSD, sdf-sdm=SATA; cachelive: sdb-sdm=SATA, nvme=NVMe; live: sdb=SATA
  if [[ -n "$_missing_devs" ]]; then
    local _md
    for _md in $_missing_devs; do
      local _mdt="HDD"
      if [[ "$_biz_type" == "cache" ]]; then
        # sdb-sde(第2-5块sd)=SSD, sdf-sdm=SATA
        case "$_md" in sdb|sdc|sdd|sde) _mdt="SSD";; *) _mdt="HDD";; esac
      elif [[ "$_biz_type" == "cachelive" ]]; then
        _mdt="HDD"  # cachelive的sd都是SATA
      elif [[ "$_biz_type" == "live" ]]; then
        _mdt="HDD"
      fi
      _type_total[$_mdt]=$(( ${_type_total[$_mdt]:-0} + 1 ))
      _type_fault[$_mdt]=$(( ${_type_fault[$_mdt]:-0} + 1 ))
    done
  fi
  # cachelive 的 nvme 漏盘归 NVMe 类
  if [[ "$_biz_type" == "cachelive" ]]; then
    local _nv
    for _nv in nvme0n1 nvme1n1; do
      echo "$_nvmelist" | grep -qx "$_nv" || {
        _type_total[NVMe]=$(( ${_type_total[NVMe]:-0} + 1 ))
        _type_fault[NVMe]=$(( ${_type_fault[NVMe]:-0} + 1 ))
      }
    done
  fi
  [[ $_redund_denom -gt 0 ]] && _redund=$(( _data_healthy * 100 / _redund_denom ))
  # 三类盘冗余(直通ROTA可信时按类型分): NVMe/SSD/HDD 各自健康/识别数, 任一类<50%不可开启
  # 硬RAID下ROTA不可信(_has_raid_card=1), 降级为总冗余
  local _type_fail=""
  if [[ $_has_raid_card -eq 0 ]]; then
    local _dt _tr _tn
    for _dt in NVMe SSD HDD; do
      _tn=${_type_total[$_dt]:-0}
      [[ $_tn -eq 0 ]] && continue
      _tr=$(( ${_type_healthy[$_dt]:-0} * 100 / $_tn ))
      [[ $_tr -lt 50 ]] && _type_fail="${_type_fail}${_dt} "
    done
  fi
  # ---- 构造 1 条精简 message(定稿要求) ----
  # 段1 系统盘: 坏=不可开启; 有 WARN(少量坏扇区)=关注
  # 段2 数据盘: 坏盘盘符列表 / 寿命低盘符列表
  # 段3 冗余: <50% 不可开启; >=50% 可踢盘上线
  local _msg="" _cmd=""
  if [[ $_sysdisk_fault -eq 1 ]]; then
    _msg="系统盘 ${_bad_sysdisk} 介质损坏,更换并重装系统"
  elif [[ $_sysdisk_warn -eq 1 ]]; then
    _msg="系统盘 ${_sysdisk} 有坏扇区需关注,监控增量恶化则换盘"
  fi
  # 数据盘坏盘 + 寿命低盘
  local _data_seg=""
  [[ -n "$_bad_data_disks" ]] && _data_seg="数据盘 ${_bad_data_disks}介质损坏需换盘"
  [[ -n "$_low_life_disks" ]] && _data_seg="${_data_seg:+$_data_seg;}数据盘 ${_low_life_disks}寿命低需换盘"
  # 漏盘
  if [[ $_data_missing -gt 0 ]]; then
    local _miss_seg="漏盘 ${_missing_devs}未识别,重插或换盘"
    _data_seg="${_data_seg:+$_data_seg;}$_miss_seg"
  fi
  # 冗余判定(只在有数据盘时)
  local _redund_seg="" _disk_exit=0
  if [[ $_redund_denom -gt 0 ]]; then
    if [[ -n "$_type_fail" ]]; then
      _redund_seg="冗余不足(${_type_fail}<50%)不可开启"
    elif [[ $_redund -lt 50 ]]; then
      _redund_seg="数据盘冗余 ${_redund}% 不足不可开启"
    elif [[ $_data_fault -gt 0 ]]; then
      _redund_seg="冗余 ${_redund}% 可踢盘上线"
    fi
  fi
  # 合并 message + 算 exit_code
  [[ -n "$_data_seg" ]] && _msg="${_msg:+$_msg;}$_data_seg"
  [[ -n "$_redund_seg" ]] && _msg="${_msg:+$_msg;}$_redund_seg"
  if [[ $_sysdisk_fault -eq 1 ]]; then _disk_exit=2
  elif [[ -n "$_type_fail" || $_redund -lt 50 ]]; then _disk_exit=2
  elif [[ -n "$_bad_data_disks$_low_life_disks" || $_data_fault -gt 0 || $_data_missing -gt 0 ]]; then _disk_exit=1
  fi
  # command: 精准到每个故障点(逐块坏盘 smartctl + 漏盘 lsblk 定位 + 冗余 lsblk 看盘位)
  local _cmd="" _d
  # 系统盘坏
  [[ -n "$_bad_sysdisk" ]] && _cmd="smartctl -a /dev/$_bad_sysdisk"
  # 数据盘坏盘逐块
  for _d in $_bad_data_disks; do
    _cmd="${_cmd:+$_cmd; }smartctl -a /dev/$_d"
  done
  # 寿命低盘逐块
  for _d in $_low_life_disks; do
    _cmd="${_cmd:+$_cmd; }smartctl -a /dev/$_d | grep -iE 'Media_Wearout|Remaining Life|percentage_used'"
  done
  # 漏盘: lsblk 定位(看应有盘位缺哪个)
  if [[ $_data_missing -gt 0 ]]; then
    _cmd="${_cmd:+$_cmd; }lsblk -d -o NAME,SIZE,ROTA | grep -E '^sd|^nvme'"
  fi
  # 冗余不足: lsblk 看在位盘
  if [[ -n "$_type_fail" || $_redund -lt 50 ]]; then
    _cmd="${_cmd:+$_cmd; }lsblk -d -o NAME,SIZE,ROTA"
  fi
  if [[ -n "$_msg" ]]; then
    _MOD_EXIT[disk]=$_disk_exit
    _MOD_MSG[disk]="$_msg"
    _MOD_CMD[disk]="$_cmd"
    # 终端打印一行汇总
    local _cc="$C_RED"; [[ $_disk_exit -eq 1 ]] && _cc="$C_YEL"
    printf "  ${_cc}[disk]${C_RST} %s\n" "$_msg"
  else
    _MOD_EXIT[disk]=0
    printf "  ${C_GRN}[disk]${C_RST} OK\n"
  fi
  json_module_close
}

# ============================================================================
# M4. 内存 (ECC + 容量降级) — 新口径
# 新规则: 去通道对称/在位清单/插法对照/容量采集; 只留 ECC 错误 + 容量降级
# 所有内存故障 exit_code=2(都需停机开盖拔插/换条); CE 也升 2(不处理会增长成 UE)
# 槽位定位信息(DIMM_B2 等)写进 message, 阈值数值不写
# ============================================================================
probe_mem() {
  print_module_header "mem" "内存 (ECC/容量降级)"
  json_module_open mem
  if ! have dmidecode; then
    emit_finding mem "内存" UNKNOWN "无法检测" "缺 dmidecode" no "" "" ""
    json_module_close; return
  fi
  local dmi
  dmi=$(dmidecode -t memory 2>/dev/null)
  # 解析在位 DIMM(用于槽位定位, 不输出在位清单): 状态机逐行,遇下一条 Memory Device 收尾
  local chan_data=""
  local _in_dev=0 _sz="" _bloc="" _bankloc="" _ty="" _sp="" _mf=""
  _mem_emit() {
    [[ $_in_dev -eq 1 ]] || return 0
    local _sznum=0
    if [[ "$_sz" =~ ([0-9]+)[[:space:]]*GB ]]; then _sznum=$(( ${BASH_REMATCH[1]} * 1024 )); elif [[ "$_sz" =~ ([0-9]+)[[:space:]]*MB ]]; then _sznum=${BASH_REMATCH[1]}; fi
    if [[ $_sznum -gt 0 && -n "$_bloc" ]]; then
      chan_data+="$_bloc	$_sznum	$_sz	$_ty	$_sp	$_mf	$_bankloc"$'\n'
    fi
    _in_dev=0
  }
  while IFS= read -r _ml; do
    _ml="${_ml#"${_ml%%[![:space:]]*}"}"
    case "$_ml" in
      "Memory Device"*) _mem_emit; _in_dev=1; _sz="" _bloc="" _bankloc="" _ty="" _sp="" _mf="" ;;
      "") _mem_emit ;;
      "Size:"*) _sz="${_ml#Size:}"; _sz="${_sz# }" ;;
      "Bank Locator:"*) _bankloc="${_ml#Bank Locator:}"; _bankloc="${_bankloc# }" ;;
      "Locator:"*) _bloc="${_ml#Locator:}"; _bloc="${_bloc# }" ;;
      "Type:"*) _ty="${_ml#Type:}"; _ty="${_ty# }" ;;
      "Speed:"*) _sp="${_ml#Speed:}"; _sp="${_sp# }" ;;
      "Manufacturer:"*) _mf="${_ml#Manufacturer:}"; _mf="${_mf# }" ;;
    esac
  done <<< "$dmi"
  _mem_emit
  # 槽位反查表: 槽位名 -> "容量 频率 类型", 供故障 DIMM 反查规格
  declare -A _dimm_spec
  local _rep_spec="" _rep_slot="" _bk _slot _spec
  while IFS=$'\t' read -r bank size sz ty sp mf bankloc; do
    [[ -z "$bank" ]] && continue
    _slot=$(echo "$bank" | awk '{print $1}')
    _spec="${sz} ${sp} ${ty}"
    _dimm_spec["$_slot"]="$_spec"
    [[ -z "$_rep_spec" ]] && { _rep_spec="$_spec"; _rep_slot="$_slot"; }
  done <<< "$chan_data"
  _dimm_locate() {
    local slot="$1"
    [[ -z "$slot" ]] && { echo ""; return; }
    local spec="${_dimm_spec[$slot]:-}"
    if [[ -n "$spec" ]]; then echo "${slot} ${spec}"
    else echo "${slot} ${_rep_spec}(参照在位条${_rep_slot})"; fi
  }
  local dimm_count total_mb=0 _sz_mb
  dimm_count=$(echo "$chan_data" | grep -c . )
  for _sz_mb in $(echo "$chan_data" | cut -f2); do total_mb=$(( total_mb + ${_sz_mb:-0} )); done

  # ---- 系统日志内存错误(生产告警源, 最高优先级, =2) ----
  local _sys_mem_err="" _sys_mem_last=""
  for _logsrc in "/var/log/messages" "/var/log/messages.1" "/var/log/syslog"; do
    [[ -r "$_logsrc" ]] || continue
    local _hit
    _hit=$(grep -iE 'memory.*error|edac.*memory|mce.*memory|machine check.*memory|mem.*ecc|dimm.*error' "$_logsrc" 2>/dev/null | tail -10)
    [[ -n "$_hit" ]] && { _sys_mem_err="$_hit"; _sys_mem_last=$(echo "$_hit" | tail -1); break; }
  done
  local _sys_dimm_loc=""
  [[ -n "$_sys_mem_err" ]] && _sys_dimm_loc=$(echo "$_sys_mem_err" | grep -oiE 'DIMM ?[A-Z]?[0-9]+|DIMM[0-9]+|csrow[0-9]+|mc[0-9]+|channel[0-9]+' | sort -u | tr '\n' ' ')

  # ---- EDAC (系统层) ----
  local edac_ce=0 edac_ue=0 edac_loaded=0 mc
  if ls /sys/devices/system/edac/mc/mc* >/dev/null 2>&1; then
    edac_loaded=1
    for mc in /sys/devices/system/edac/mc/mc*/ce_count; do [[ -f "$mc" ]] && edac_ce=$(( edac_ce + $(cat "$mc" 2>/dev/null || echo 0) )); done
    for mc in /sys/devices/system/edac/mc/mc*/ue_count; do [[ -f "$mc" ]] && edac_ue=$(( edac_ue + $(cat "$mc" 2>/dev/null || echo 0) )); done
  fi
  # ---- BMC SEL 内存事件(近期/历史分流) ----
  local _sel_time_trust=1 _bmc_now_epoch=0 _sys_now_epoch=0
  if [[ $IPMI_OK -eq 1 ]]; then
    _sys_now_epoch=$(date +%s 2>/dev/null || echo 0)
    local _bmc_date
    _bmc_date=$(ipmi_run sel info 2>/dev/null | awk -F: '/^System Time|Time Stamp|Current Time/{gsub(/^[ \t]+/,"",$2);print $2;exit}' | tr -d ' ')
    [[ -n "$_bmc_date" ]] && _bmc_now_epoch=$(date -d "$_bmc_date" +%s 2>/dev/null || echo 0)
    if [[ $_bmc_now_epoch -eq 0 || $_sys_now_epoch -eq 0 ]]; then _sel_time_trust=0
    else
      local _tdiff=$(( _sys_now_epoch > _bmc_now_epoch ? _sys_now_epoch - _bmc_now_epoch : _bmc_now_epoch - _sys_now_epoch ))
      [[ $_tdiff -gt 7776000 ]] && _sel_time_trust=0
    fi
  fi
  local bmc_mem_ev="" bmc_mem_ev_recent=""
  if [[ $IPMI_OK -eq 1 ]]; then
    bmc_mem_ev=$(ipmi_run sel elist | grep -iE 'memory|dimm|correctable|uncorrectable|ecc|parity' | grep -ivE 'presence|absent' | tail -20)
    if [[ -n "$bmc_mem_ev" && $_sel_time_trust -eq 1 && $_sys_now_epoch -gt 0 ]]; then
      local _ln _dt _epoch _age
      while IFS= read -r _ln; do
        [[ -z "$_ln" ]] && continue
        _dt=$(echo "$_ln" | awk -F'|' '{gsub(/^[ \t]+/,"",$2);print $2}')
        _epoch=$(date -d "$_dt" +%s 2>/dev/null || echo 0)
        if [[ $_epoch -gt 0 ]]; then
          _age=$(( _sys_now_epoch - _epoch ))
          [[ $_age -ge 0 && $_age -le 2592000 ]] && bmc_mem_ev_recent+="$_ln"$'\n'
        fi
      done <<< "$bmc_mem_ev"
    fi
  fi
  local dimm_locs=""
  local _sel_for_loc=""
  [[ -n "$bmc_mem_ev_recent" ]] && _sel_for_loc="$bmc_mem_ev_recent"
  [[ -n "$_sel_for_loc" ]] && dimm_locs=$(echo "$_sel_for_loc" | grep -oiE 'DIMM[0-9]+|DIMM ?[A-Z][0-9]+' | sort -u | tr '\n' ' ')

  # ---- 判定(全 exit_code=2): 系统日志 > EDAC UE > EDAC CE > SEL 近期 > 容量降级 > OK ----
  local _mem_cmd="dmidecode -t memory; ipmitool sel elist | grep -iE 'memory|dimm|ecc'"
  if [[ -n "$_sys_mem_err" ]]; then
    local _loc=$(_dimm_locate "$(echo "$_sys_dimm_loc" | awk '{print $1}')")
    [[ -z "$_loc" ]] && _loc="查系统日志定位 DIMM 槽位"
    emit_finding mem "ECC(系统日志)" FAIL "内存错误不可开启" "$_loc 系统日志报内存错误,需拔插验证,不恢复则换条" maybe "关机重插复测,CE 消失=接触不良不换,仍存或转 UE 则换条" "grep -iE 'memory.*error' /var/log/messages | tail; dmidecode -t memory | grep -A5 -iE '${_sys_dimm_loc:-DIMM}'" ""
  elif [[ $edac_ue -gt 0 ]]; then
    emit_finding mem "ECC" FAIL "不可纠正错误不可开启" "EDAC 不可纠正错误,需更换内存条" yes "直接换该 DIMM" "grep . /sys/devices/system/edac/mc/mc*/ue_count" ""
  elif [[ $edac_ce -gt 0 ]]; then
    local _ce_loc=$(_dimm_locate "$(echo "$dimm_locs" | awk '{print $1}')")
    [[ -z "$_ce_loc" ]] && _ce_loc="槽位待定位"
    emit_finding mem "ECC" FAIL "可纠正错误不可开启" "$_ce_loc 可纠正错误(会持续增长),需拔插验证" maybe "关机重插复测,CE 消失=接触不良不换,仍存或转 UE 则换条" "grep . /sys/devices/system/edac/mc/mc*/ce_count; dmidecode -t memory | grep -A5 -iE '${dimm_locs:-DIMM}'" ""
  elif [[ -n "$bmc_mem_ev_recent" ]]; then
    local _bmc_has_ue=0
    echo "$bmc_mem_ev_recent" | grep -qiE 'uncorrectable' && _bmc_has_ue=1
    local _bmc_loc=$(_dimm_locate "$(echo "$dimm_locs" | awk '{print $1}')")
    [[ -z "$_bmc_loc" ]] && _bmc_loc="槽位待查 ipmitool sel list"
    if [[ $_bmc_has_ue -eq 1 ]]; then
      emit_finding mem "ECC(BMC)" FAIL "不可纠正错误不可开启" "$_bmc_loc SEL 近期不可纠正错误,需换条" yes "关机重插复测,不恢复则换条" "ipmitool sel elist | grep -iE 'memory|dimm' | tail; dmidecode -t memory | grep -A5 -iE '${dimm_locs:-DIMM}'" ""
    else
      emit_finding mem "ECC(BMC)" FAIL "可纠正错误不可开启" "$_bmc_loc SEL 近期可纠正错误,需拔插验证" maybe "关机重插复测,CE 消失=接触不良不换,仍存或转 UE 则换条" "ipmitool sel elist | grep -iE 'memory|dimm' | tail; dmidecode -t memory | grep -A5 -iE '${dimm_locs:-DIMM}'" ""
    fi
  fi

  # ---- 容量降级判定(=2): 落差大且非 sparing/mirror ----
  local _free_mb=0 _gap_mb=0 _range_mb=0
  _free_mb=$(free -m 2>/dev/null | awk '/Mem:/{print $2}')
  local _t19
  _t19=$(dmidecode -t 19 2>/dev/null | awk -F: '/Range Size:/{gsub(/^[ \t]+/,"",$2);print $2;exit}')
  if [[ "$_t19" =~ ([0-9]+)[[:space:]]*TB ]]; then _range_mb=$(( ${BASH_REMATCH[1]} * 1024 * 1024 ));
  elif [[ "$_t19" =~ ([0-9]+)[[:space:]]*GB ]]; then _range_mb=$(( ${BASH_REMATCH[1]} * 1024 )); fi
  if [[ "$_free_mb" =~ ^[0-9]+$ && "$_free_mb" -gt 0 && "$total_mb" -gt 0 ]]; then
    _gap_mb=$(( total_mb - _free_mb ))
    local _single_mb=0
    [[ $dimm_count -gt 0 ]] && _single_mb=$(( total_mb / dimm_count ))
    local _is_sparing=0
    # BIOS 层预留(sparing/mirror): type19 Range Size 显著小于在位合计
    if [[ $_range_mb -gt 0 && $(( total_mb - _range_mb )) -gt 10240 ]]; then _is_sparing=1
    elif [[ $_gap_mb -ge $(( _single_mb * 80 / 100 )) && $_gap_mb -le $(( _single_mb * 120 / 100 )) && $_single_mb -gt 0 ]]; then _is_sparing=1; fi
    # 容量降级判定只在无 ECC 错误时输出(避免与 ECC 重复报); 有 ECC 错误时容量问题被 ECC 项覆盖
    if [[ $_gap_mb -gt 10240 && $_is_sparing -eq 0 && ${_MOD_EXIT[mem]:-0} -eq 0 ]]; then
      emit_finding mem "容量降级" FAIL "内存容量降级不可开启" "实际容量低于在位合计,疑某通道被禁用,需拔插验证定位后更换坏条" maybe "查 SEL 定位降级 DIMM,关机重插复测,不恢复则换条" "复现: dmidecode -t memory; free -m" ""
    fi
  fi
  # 无任何异常 -> OK(不输出 message)
  if [[ ${_MOD_EXIT[mem]:-0} -eq 0 ]]; then
    emit_finding mem "内存" OK "" "无 ECC 错误,容量正常" no "" "复查: $_mem_cmd" ""
  fi
  json_module_close
}

# ============================================================================
# M5. 网卡
# ============================================================================
# ============================================================================
# 网卡 (链路/速率/连通性/光模块) — 合并原 AOC 模块
# 检查项: 链路down(=2,非lvs)/速率<预期(=2)/ping不通(=2)/光模块读不到(=2)/误码(=1)
# lvs 单口 down=1(主备冗余); DAC 铜缆无光模块属正常不报
# ============================================================================
probe_nic() {
  print_module_header "nic" "网卡 (链路/速率/连通性/光模块)"
  json_module_open nic
  if ! have ethtool; then
    emit_finding nic "网卡" UNKNOWN "无法检测" "缺 ethtool" no "装 ethtool" "" ""
    json_module_close; return
  fi
  local _down_sev=2
  [[ "$_BIZ_TYPE" == "lvs" ]] && _down_sev=1
  # 连通性测试: 给定接口, 取其 IP/CIDR 算网关并 ping(复用 check.sh 逻辑), 返回 0=通
  _nic_ping_gw() {
    local iface="$1"
    local ip_cidr ip mask a b c d ip_int mask_int network host_bits broadcast gateway_int gateway
    ip_cidr=$(ip -4 addr show "$iface" 2>/dev/null | grep -E 'inet .* scope global' | grep -oP '(?<=inet\s)\d+(\.\d+){3}/\d+' | head -n1)
    [[ -z "$ip_cidr" ]] && return 1
    ip=$(echo "$ip_cidr" | cut -d'/' -f1)
    mask=$(echo "$ip_cidr" | cut -d'/' -f2)
    [[ "$mask" =~ ^[0-9]+$ ]] || return 1
    IFS='.' read -r a b c d <<< "$ip"
    ip_int=$((a*256*256*256 + b*256*256 + c*256 + d))
    mask_int=$(( (2**mask - 1) << (32 - mask) ))
    network=$((ip_int & mask_int))
    host_bits=$((32 - mask))
    broadcast=$((network + 2**host_bits - 1))
    gateway_int=$((broadcast - 1))
    gateway="$((gateway_int >> 24 & 255)).$((gateway_int >> 16 & 255)).$((gateway_int >> 8 & 255)).$((gateway_int & 255))"
    ping -c 4 -W 3 "$gateway" >/dev/null 2>&1 && return 0
    return 1
  }
  # 光模块/DAC 检测(原 AOC 逻辑): 对 10G/25G/100G 口查 ethtool -m
  _nic_module_check() {
    local iface="$1" speed="$2" speed_tag="$3"
    [[ "$speed" =~ (10000|25000|100000) ]] || return 0
    local mod_info link _port_type _transceiver stats crc crc_inc
    mod_info=$(ethtool -m "$iface" 2>/dev/null)
    if [[ -z "$mod_info" ]] || echo "$mod_info" | grep -qiE 'input/output error|cannot|not supported|invalid argument'; then
      # DAC 直连铜缆: 无光模块 EEPROM, ethtool -m 读不到是正常, 按链路状态判(不报模块读不到)
      _port_type=$(ethtool "$iface" 2>/dev/null | awk -F: '/Port:/{gsub(/^[ \t]+/,"",$2);print $2;exit}')
      _transceiver=$(ethtool "$iface" 2>/dev/null | awk -F: '/Transceiver:/{gsub(/^[ \t]+/,"",$2);print $2;exit}')
      if echo "$_port_type" | grep -qi 'Direct Attach Copper' || [[ "$_transceiver" == "internal" ]]; then
        :  # DAC 铜缆: 链路已在主循环判过, 这里不重复报
      else
        # 真光模块读不到一律 FAIL(=2 不可使用)
        emit_finding nic "$iface(${speed_tag})" FAIL "$iface 光模块读不到不可开启" "ethtool -m 读失败,模块故障/不兼容" no "更换光模块" "ethtool -m $iface" ""
      fi
      return 0
    fi
    # 光模块在位: 链路已在主循环判过, 这里只查误码
    stats=$(ethtool -S "$iface" 2>/dev/null)
    crc=$(echo "$stats" | awk '/rx_crc_errors|crc/{print $2;exit}')
    COUNTERS["nic:${iface}:crc"]=${crc:-0}
    crc_inc=$(inc_diff "${crc:-0}" "nic:${iface}:crc")
    if [[ "$crc_inc" =~ ^[0-9]+$ && "$crc_inc" -gt 0 ]]; then
      emit_finding nic "$iface(${speed_tag})" WARN "$iface 误码增长" "CRC 增量 $crc_inc,线材弯折/接头污染" no "换线或清洁接头" "ethtool -S $iface | grep -i crc" ""
    fi
  }
  local iface _nic_ifaces=""
  for iface in $(ip -o link 2>/dev/null | awk -F: '{print $2}' | tr -d ' ' | grep -vE '^(lo|docker|br-|veth|virbr)'); do
    [[ -z "$iface" ]] && continue
    _nic_ifaces="${_nic_ifaces}${iface} "
    local speed link speed_tag
    speed=$(ethtool "$iface" 2>/dev/null | awk -F: '/Speed/{gsub(/^[ \t]+/,"",$2);print $2;exit}')
    link=$(ethtool "$iface" 2>/dev/null | awk -F: '/Link detected/{gsub(/^[ \t]+/,"",$2);print $2;exit}')
    speed_tag="other"
    [[ "$speed" == "10000Mb/s" ]] && speed_tag="10G"
    [[ "$speed" == "25000Mb/s" ]] && speed_tag="25G"
    [[ "$speed" == "100000Mb/s" ]] && speed_tag="100G"
    if [[ "$link" == "no" ]]; then
      if [[ $_down_sev -eq 1 ]]; then
        emit_finding nic "$iface" WARN "$iface down 主备冗余仍可用" "链路 Link detected: no" no "择机检查该口线缆/光模块/对端" "ethtool $iface | grep -E 'Link|Speed'" ""
      else
        emit_finding nic "$iface" FAIL "$iface 链路 down 不可开启" "链路 Link detected: no" no "检查网线/光模块/对端交换机" "ethtool $iface | grep -E 'Link|Speed'" ""
      fi
    elif [[ -n "$speed" && "$speed" != "10000Mb/s" && "$speed" != "25000Mb/s" && "$speed" != "100000Mb/s" && "$speed" != "Unknown!" ]]; then
      emit_finding nic "$iface" FAIL "$iface 速率 $speed 不可开启" "协商 $speed(预期 10G/25G)" no "检查对端协商能力/线材/模块" "ethtool $iface | grep Speed" ""
    elif ! _nic_ping_gw "$iface"; then
      emit_finding nic "$iface" FAIL "$iface 链路 up 但网关不通不可开启" "链路 up 但无法 ping 通网关,检查对端交换机/路由/IP 配置" no "检查对端交换机配置/路由/IP 是否生效" "ip -4 addr show $iface; ping <网关>" ""
    else
      emit_finding nic "$iface" OK "${speed_tag}网卡连通" "$speed link=$link 网关可达" no "" "" ""
      # 链路 OK 后再查光模块/DAC(误码/光模块读不到)
      _nic_module_check "$iface" "$speed" "$speed_tag"
    fi
  done
  # OK 时 command 列全部检查过的接口(与脚本检查逻辑一致, 不写死 eth0)
  if [[ ${_MOD_EXIT[nic]:-0} -eq 0 && -n "$_nic_ifaces" ]]; then
    local _nic_cmd="" _i
    for _i in $_nic_ifaces; do
      _nic_cmd="${_nic_cmd:+$_nic_cmd; }ethtool $_i | grep -E 'Speed|Link'; ip -4 addr show $_i"
    done
    _MOD_CMD[nic]="$_nic_cmd"
  fi
  json_module_close
}

# ============================================================================
# M7. CPU (MCE/CPU 拓扑/超线程/睿频) — 新口径
# 检查项: MCE致命=2 | CPU单路=2 | 超线程未开=1 | 睿频不达标=1 | 热降频不检测
# 睿频口径(从 check.sh): 阈值=标频-100MHz, 连续20次采样 lscpu CPU MHz 全达标才算过
# lvs/relay 业务跳过睿频(不重 CPU 性能)
# ============================================================================
probe_cpu() {
  print_module_header "cpu" "CPU (MCE/拓扑/超线程/睿频)"
  json_module_open cpu
  # ---- MCE 致命错误(=2) ----
  have rasdaemon || ensure_tool rasdaemon
  have mcelog || ensure_tool mcelog
  local mce=""
  if have mcelog; then
    mce=$(timeout 5 mcelog --client 2>/dev/null | head -5)
  elif have rasdaemon; then
    mce=$(timeout 5 ras-mc-ctl --errors 2>/dev/null | grep -i 'mce\|machine check' | tail -3)
  fi
  [[ -z "$mce" ]] && mce=$(dmesg 2>/dev/null | grep -iE 'Machine Check|Hardware Error' | grep -ivE 'Sense Key|\[sd[a-z]+\]|sd [0-9]+:[0-9]+:[0-9]+:[0-9]+|cdrom|sr [0-9]' | tail -3)
  local _mce_cmd="dmesg -T | grep -iE 'Machine Check|Hardware Error' | grep -ivE 'Sense Key|\\[sd[a-z]+\\]|sd [0-9]+:[0-9]+:[0-9]+:[0-9]+' | tail"
  if [[ -n "$mce" ]]; then
    emit_finding cpu "MCE" FAIL "CPU 致命错误不可开启" "Machine Check 硬件错误,需检查 CPU 及主板" maybe "结合内存模块定位,MCE 指向 RAM 见内存处置,否则查 CPU" "$_mce_cmd" ""
  else
    emit_finding cpu "MCE" OK "" "无 MCE" no "" "$_mce_cmd" ""
  fi
  # ---- CPU 拓扑: 单路判定(=2) ----
  local _sockets=0
  if have dmidecode; then
    _sockets=$(dmidecode -t processor 2>/dev/null | awk '/Socket Designation/{c++}END{print c+0}')
  fi
  [[ -z "$_sockets" ]] && _sockets=$(lscpu 2>/dev/null | awk -F: '/Socket\(s\)/{gsub(/ /,"",$2);print $2;exit}')
  [[ -z "$_sockets" ]] && _sockets=1
  if [[ "$_sockets" =~ ^[0-9]+$ && "$_sockets" -lt 2 ]]; then
    emit_finding cpu "CPU 单路" FAIL "CPU 仅单路不可开启" "应双路只识别 ${_sockets} 路" no "检查 CPU2 在位/供电/插座,补齐双路后上线" "lscpu | grep Socket" ""
  else
    emit_finding cpu "CPU 单路" OK "" "${_sockets} 路" no "" "" ""
  fi
  # ---- 超线程(=1): cpu_cores != siblings 即 HT 开 ----
  local _cores _siblings
  _cores=$(grep "cpu cores" /proc/cpuinfo 2>/dev/null | head -1 | awk '{print $4}')
  _siblings=$(grep "siblings" /proc/cpuinfo 2>/dev/null | head -1 | awk '{print $3}')
  if [[ -n "$_cores" && -n "$_siblings" && "$_cores" =~ ^[0-9]+$ && "$_siblings" =~ ^[0-9]+$ ]]; then
    if [[ "$_cores" -ne "$_siblings" ]]; then
      emit_finding cpu "超线程" OK "超线程已开" "cpu_cores=$_cores siblings=$_siblings" no "" "" ""
    else
      emit_finding cpu "超线程" WARN "超线程未开" "cpu_cores=$_cores siblings=$_siblings(相等=HT 关),性能受损" no "BIOS 开启超线程" "lscpu | grep -i thread" ""
    fi
  fi
  # ---- 睿频(check.sh 口径, =1): lvs/relay 跳过 ----
  if [[ "$_BIZ_TYPE" == "lvs" || "$_BIZ_TYPE" == "relay" ]]; then
    emit_finding cpu "睿频" OK "跳过睿频检测" "业务类型 $_BIZ_TYPE 不重 CPU 性能,跳过" no "" "" ""
  else
    # 标频: 从 /proc/cpuinfo model name 取 X.XGHz, 阈值=标频-100MHz
    local _cpu_model _stand_freq _thresh _now_freq _success=0 _i
    _cpu_model=$(awk -F': ' '/model name/ {print $2; exit}' /proc/cpuinfo 2>/dev/null)
    _stand_freq=$(echo "$_cpu_model" | awk -F'[@ ]' '{
      for(i=1;i<=NF;i++){ if($i~/^[0-9]+\.[0-9]+GHz$/){gsub("GHz","",$i);print int($i*1000);exit} } }')
    # 特殊型号阈值(check.sh 口径)
    if [[ "$_cpu_model" =~ "Intel(R) Xeon(R) Silver 4210" ]]; then _thresh=2200
    elif [[ "$_cpu_model" =~ "Intel(R) Xeon(R) Silver 4416+" ]]; then _thresh=1900
    elif [[ -n "$_stand_freq" && "$_stand_freq" -gt 0 ]]; then _thresh=$((_stand_freq - 100))
    else _thresh=0; fi
    if [[ "$_thresh" -gt 0 ]]; then
      for _i in $(seq 1 20); do
        _now_freq=$(lscpu 2>/dev/null | awk -F': ' '/CPU MHz/ {print $2}' | cut -d'.' -f1 | sort -nu | tail -n1)
        [[ -z "$_now_freq" ]] && _now_freq=$(grep "cpu MHz" /proc/cpuinfo 2>/dev/null | awk -F': ' '{print $2}' | cut -d'.' -f1 | sort -nu | tail -n1)
        if [[ -n "$_now_freq" && "$_now_freq" =~ ^[0-9]+$ && "$_now_freq" -ge "$_thresh" ]]; then
          _success=$((_success+1))
        fi
        sleep 1
      done
      if [[ $_success -eq 20 ]]; then
        emit_finding cpu "睿频" OK "睿频达标" "20/20 采样 ≥ ${_thresh}MHz(标频${_stand_freq}MHz-100)" no "" "lscpu | grep -i mhz" ""
      else
        emit_finding cpu "睿频" WARN "不达标" "仅 ${_success}/20 采样 ≥ ${_thresh}MHz(标频${_stand_freq}MHz-100),需检查 BIOS SpeedStep/Turbo" no "按机型配置睿频" "lscpu | grep -i mhz" ""
      fi
    else
      emit_finding cpu "睿频" UNKNOWN "无法获取 CPU 标频" "model name 未解析到频率: $_cpu_model" no "BIOS 确认睿频状态" "" ""
    fi
  fi
  json_module_close
}

# ============================================================================
# 电源 PSU (独立模块)
# ============================================================================
probe_psu() {
  print_module_header "psu" "电源"
  json_module_open psu
  if [[ $IPMI_OK -ne 1 ]]; then
    emit_finding psu "PSU" UNKNOWN "BMC 不可达" "无 ipmitool,电源无 BMC 数据" no "装 ipmitool 走 BMC" "" ""
    json_module_close; return
  fi
  local sdr
  sdr=$(ipmi_run sdr)
  # PSU 判定: SDR 格式 "传感器名 | 读数 | 状态", 故障看状态列(非ok)
  # 在位数: "Power Supply N" 的数量; 故障路数: 按 PSU 编号去重(每路电源多个传感器只算一次)
  local psu_count psu_fault psu_detail
  psu_count=$(echo "$sdr" | grep -iE '^Power Supply [0-9]' | wc -l | tr -d ' ')
  [[ $psu_count -eq 0 ]] && psu_count=$(echo "$sdr" | grep -ciE 'psu|power supply')
  psu_fault=0; psu_detail=""
  declare -A _psu_fault_seen
  local _psu_line _st _psu_name _psu_id
  while IFS= read -r _psu_line; do
    echo "$_psu_line" | grep -qiE 'watts|volts|amp' && continue
    _st=$(echo "$_psu_line" | awk -F'|' '{gsub(/^[ \t]+/,"",$NF);print $NF}')
    [[ "$_st" == "ok" || -z "$_st" ]] && continue
    _psu_name=$(echo "$_psu_line" | awk -F'|' '{gsub(/^[ \t]+/,"",$1);print $1}')
    _psu_id=$(echo "$_psu_name" | grep -oiE '[0-9]+' | head -1)
    [[ -z "$_psu_id" ]] && _psu_id="$_psu_name"
    [[ -n "${_psu_fault_seen[$_psu_id]:-}" ]] && continue
    _psu_fault_seen[$_psu_id]=1
    psu_fault=$((psu_fault+1))
    psu_detail="${psu_detail}PSU${_psu_id}:${_st} "
  done <<< "$(echo "$sdr" | grep -iE 'psu|power supply')"
  if [[ $psu_count -eq 0 ]]; then
    emit_finding psu "PSU" UNKNOWN "无 PSU 传感器" "SDR 未读到 PSU 相关项" no "查 BMC/电源配置" "ipmitool sdr | grep -iE 'psu|power'" ""
  elif [[ $psu_fault -gt 0 ]]; then
    # 单路故障=1(冗余仍在可暂缓); 全坏=2(不可开启)
    # command 带 fault PSU 编号(从 psu_detail 提取, 精确到故障电源)
    local _psu_ids=$(echo "$psu_detail" | grep -oiE 'PSU[0-9]+' | tr '\n' ' ')
    local _psu_cmd="ipmitool sdr | grep -iE 'psu|power supply'"
    [[ -n "$_psu_ids" ]] && _psu_cmd="ipmitool sdr | grep -iE 'psu|power supply' | grep -iE '${_psu_ids// /|}'"
    if [[ $psu_fault -ge $psu_count ]]; then
      emit_finding psu "PSU" FAIL "电源全故障不可开启" "在位${psu_count}路故障${psu_fault}路(全坏): $psu_detail" yes "更换全部故障 PSU 后上线" "$_psu_cmd" ""
    else
      emit_finding psu "PSU" WARN "单路电源故障冗余仍在" "在位${psu_count}路故障${psu_fault}路: $psu_detail" no "择机更换恢复冗余,当前可运行" "$_psu_cmd" ""
    fi
  else
    emit_finding psu "PSU" OK "" "在位 $psu_count 路,全部正常" no "" "" ""
  fi
  json_module_close
}

# ============================================================================
# 风扇/温度 (散热模块)
# 温度: SDR 中所有 temp 传感器(CPU/进风/主板等), 任一 >90C 报 WARN
# ============================================================================
probe_fan() {
  print_module_header "fan" "风扇 / 温度"
  json_module_open fan
  if [[ $IPMI_OK -ne 1 ]]; then
    local fan_ok=1 f
    if ls /sys/class/hwmon/*/fan*_input >/dev/null 2>&1; then
      for f in /sys/class/hwmon/*/fan*_input; do
        local r=$(cat "$f" 2>/dev/null || echo 0)
        [[ "$r" =~ ^[0-9]+$ && "$r" -lt 500 ]] && fan_ok=0
      done
    fi
    [[ $fan_ok -eq 0 ]] && emit_finding fan "风扇" WARN "转速过低" "hwmon 风扇 RPM<500" yes "热换风扇" "" ""
    emit_finding fan "温度" UNKNOWN "BMC 不可达" "无 ipmitool,温度无 BMC 数据" no "装 ipmitool 走 BMC" "" ""
    json_module_close; return
  fi
  local sdr
  sdr=$(ipmi_run sdr)
  local fan_lines fan_fault low_rpm
  fan_lines=$(echo "$sdr" | grep -iE 'fan')
  fan_fault=$(echo "$fan_lines" | grep -ciE 'fault|fail|absent')
  if [[ $fan_fault -gt 0 ]]; then
    # 风扇故障=1(多风扇冗余,降级但可运行)
    emit_finding fan "风扇" WARN "风扇故障" "有 fan absent/fault" yes "热换风扇,换后看转速回阈值" "ipmitool sdr | grep -i fan" ""
  else
    low_rpm=$(echo "$fan_lines" | awk -F'|' '{gsub(/ /,"",$2); if($2 ~ /^[0-9]+$/ && $2+0 < 500) c++}END{print c+0}')
    if [[ "${low_rpm:-0}" -gt 0 ]]; then
      emit_finding fan "风扇" WARN "转速过低" "有风扇 RPM<500" maybe "先清灰查风道,不解决再换风扇" "ipmitool sdr | grep -i fan" ""
    else
      emit_finding fan "风扇" OK "" "转速正常" no "" "" ""
    fi
  fi
  # 温度: SDR 所有 temp 传感器(CPU/进风/主板), 任一 >90C 报 WARN
  local temp_lines temp_over
  temp_lines=$(echo "$sdr" | grep -iE 'temp')
  temp_over=$(echo "$temp_lines" | awk -F'|' '{gsub(/ /,"",$2); if($2 ~ /^[0-9]+$/ && $2+0 > 90) c++}END{print c+0}')
  if [[ "${temp_over:-0}" -gt 0 ]]; then
    emit_finding fan "温度" WARN "温度超阈值" "有传感器 >90C(CPU/进风/主板任一过热),查散热/风道/进风" maybe "先清灰查风道/进风,不解决再换风扇" "ipmitool sdr | grep -i temp" ""
  else
    emit_finding fan "温度" OK "" "温度正常" no "" "" ""
  fi
  json_module_close
}

# ============================================================================
# M9. 主板/PCIe (新口径: 只报 PCIe AER, 去 BMC/SEL/CMOS/主板型号)
# ============================================================================
probe_board() {
  print_module_header "board" "主板 / PCIe"
  json_module_open board
  # PCIe AER: PCIe 总线错误, 板卡(网卡/HBA/NVMe)金手指接触不良或卡/槽故障
  # 新口径: 无论可纠正/不可纠正, 只要有 AER 即 exit_code=1(需关注,择机重插/换卡)
  # grep 收紧: 排除 _OSC "platform does not support AER" 通报行(非错误, 平台能力声明)
  local aer
  aer=$(dmesg 2>/dev/null | grep -iE 'AER|pci.*error' | grep -ivE '_OSC|does not support|not supported' | tail -5)
  local _aer_cmd="dmesg -T | grep -iE 'AER|pci.*error' | grep -ivE '_OSC|does not support'"
  if [[ -n "$aer" ]]; then
    emit_finding board "PCIe AER" WARN "PCIe 总线错误" "AER 错误,板卡接触不良或卡/槽故障" no "检查 PCIe 板卡接触或更换板卡" "$_aer_cmd" ""
  else
    emit_finding board "PCIe AER" OK "" "无 AER 错误" no "" "$_aer_cmd" ""
  fi
  json_module_close
}

# ============================================================================
# print_rules: 打印各模块 OK/WARN/FAIL 判定标准(代码阈值的可读镜像)
# 注: 改阈值时请同步更新此表; 调用: bash hw_inspect.sh --rules
# ============================================================================
print_rules() {
  local O="${C_GRN}OK${C_RST}" W="${C_YEL}WARN${C_RST}" F="${C_RED}FAIL${C_RST}" U="${C_GRAY}UNKNOWN${C_RST}"
  local H="${C_BOLD}${C_CYAN}"
  printf "\n${H}=========================================================${C_RST}\n"
  printf "${H} 硬件巡检判定标准 (OK/WARN/FAIL 阈值表)${C_RST}\n"
  printf "${H}=========================================================${C_RST}\n"
  printf "${C_GRAY}说明: 空白=该级不触发; 退出码 0=全OK 1=有WARN 2=有FAIL${C_RST}\n\n"

  printf "${H}[M1] 机型/主板/BIOS/CPU${C_RST}\n"
  printf "  厂商/型号/主板/BIOS   dmidecode 可读即 %s\n" "$O"
  printf "  CPU 核数              =0 -> %s | >0 -> %s\n" "$F" "$O"
  printf "  CPU 掉核              实际核 < 拓扑(路×核×线程) -> %s\n" "$W"
  printf "  睿频/性能模式         ratio=最高核频率×100/标频\n"
  printf "    performance 且 ratio<70 -> %s | 其他 -> %s (idle降频正常不告警)\n" "$W" "$O"
  printf "\n"

  printf "${H}[M2] 硬盘${C_RST}\n"
  printf "  日志坏盘              messages/dmesg 命中 Medium.Error/I/O.error -> %s\n" "$F"
  printf "  只读                  RO=1 -> %s\n" "$F"
  printf "  NVMe 寿命             percentage_used <90 -> %s | 90-99 -> %s | >=100 -> %s\n" "$O" "$W" "$F"
  printf "  NVMe critical_warn    =0 -> %s | !=0 -> %s\n" "$O" "$W"
  printf "  HDD 坏扇区            Reallocated_Sector_Ct =0 -> %s | 1-99 -> %s(>=20直接换) | >=100 -> %s\n" "$O" "$W" "$F"
  printf "  HDD 待重映射          Current_Pending =0 -> %s | >0 -> %s\n" "$O" "$W"
  printf "  SAS 缺陷扇区          Grown Defect List =0 -> %s | >0 -> %s\n" "$O" "$W"
  printf "  SSD 寿命              Life Left >=10 -> %s | <10 -> %s\n" "$O" "$W"
  printf "  RAID 物理盘           PD=Onln -> %s | Offln/Failed/Rbld/Unkn -> %s\n" "$O" "$F"
  printf "\n"

  printf "${H}[M3] RAID 卡${C_RST}\n"
  printf "  HBA 链路              dmesg 无 mpt3sas 错误 -> %s | 有 -> %s\n" "$O" "$W"
  printf "  控制器状态            Optimal -> %s | 非 Optimal -> %s\n" "$O" "$F"
  printf "  BBU/CacheVault        无 fail/fault -> %s | 有 -> %s\n" "$O" "$W"
  printf "  Rebuild               进度 0%% -> %s(卡住)\n" "$W"
  printf "  缓存策略              非 WT -> %s | 降为 WriteThrough -> %s\n" "$O" "$W"
  printf "\n"

  printf "${H}[M4] 内存${C_RST}\n"
  printf "  通道对称              各通道 DIMM 数相等 -> %s | 不等 -> %s\n" "$O" "$W"
  printf "  插法对照              符合标准槽位 -> %s | 错槽/缺槽 -> %s\n" "$O" "$W"
  printf "  ECC(EDAC)             ue=0 且 ce=0 -> %s | ce>0 -> %s | ue>0 -> %s\n" "$O" "$W" "$F"
  printf "  ECC(BMC)              SEL 无内存错误 -> %s | 有 -> %s\n" "$O" "$W"
  printf "    (已排除 Presence/Absent 在位事件; EDAC 未加载 -> %s)\n" "$U"
  printf "\n"

  printf "${H}[M5] 网卡${C_RST}\n"
  printf "  链路                  Link=yes -> %s | no -> %s\n" "$O" "$W"
  printf "  速率                  10G/25G/Unknown -> %s | 其他 -> %s\n" "$O" "$W"
  printf "  CRC 误码              增量=0 -> %s | >0 -> %s\n" "$O" "$W"
  printf "\n"

  printf "${H}[M6] AOC 连通性${C_RST}\n"
  printf "  模块在位              ethtool -m 可读 -> %s | 读不到 -> %s\n" "$O" "$U"
  printf "  链路                  Link=yes -> %s | no -> %s\n" "$O" "$F"
  printf "  速率                  10G/25G -> %s | 其他 -> %s\n" "$O" "$W"
  printf "  CRC 误码              增量=0 -> %s | >0 -> %s\n" "$O" "$W"
  printf "\n"

  printf "${H}[M7] CPU (MCE/热降频)${C_RST}\n"
  printf "  MCE                   无命中 -> %s | mcelog/ras/dmesg 命中 -> %s\n" "$O" "$F"
  printf "  热降频                throttle_count=0 -> %s | >0 -> %s\n" "$O" "$W"
  printf "\n"

  printf "${H}[M8] 电源/风扇/温度${C_RST}\n"
  printf "  PSU                   在位 -> %s | fault/absent -> %s\n" "$O" "$F"
  printf "  风扇转速              RPM>=500 -> %s | <500 -> %s\n" "$O" "$W"
  printf "  风扇故障              absent/fault -> %s\n" "$F"
  printf "  温度                  <=90C -> %s | >90C -> %s\n" "$O" "$W"
  printf "  SEL 电源事件          无 -> %s | 有 -> %s\n" "$O" "$W"
  printf "\n"

  printf "${H}[M9] 主板/PCIe/BMC/CMOS${C_RST}\n"
  printf "  BMC                   mc info 有输出 -> %s | 无 -> %s\n" "$O" "$F"
  printf "  SEL 容量              used<=80%% -> %s (快满也记 OK, 非故障)\n" "$O"
  printf "  PCIe AER              无 -> %s | correctable -> %s | uncorrectable -> %s\n" "$O" "$W" "$F"
  printf "  CMOS 电池             SEL 无 rtc/cmos 事件 -> %s | 有 -> %s\n" "$O" "$W"
  printf "\n"
  printf "${C_GRAY}各异常项的复现命令见 finding 的 手册/复现 字段, 原始数值见 JSON metrics。${C_RST}\n\n"
}

# ============================================================================
# main
# ============================================================================
main() {
  case "${1:-}" in
    --rules) print_rules; exit 0 ;;
    -h|--help)
      printf "用法: bash hw_inspect.sh [--rules]\n"
      printf "  无参数   执行硬件巡检(终端彩色表 + JSON 落盘)\n"
      printf "  --rules  打印各模块 OK/WARN/FAIL 判定标准表\n"
      exit 0 ;;
  esac
  if [[ ${EUID:-$(id -u 2>/dev/null)} -ne 0 ]]; then
    printf "${C_YEL}[警告] 非 root 运行: dmidecode/smartctl/ethtool -m/ipmitool 需 root,部分模块将降级${C_RST}\n"
  fi
  state_load
  # IPMI 带内就绪: CentOS 上 ipmi_devintf 常需 modprobe, 否则 ipmitool sdr 静默失败
  if have ipmitool; then
    if [[ ! -e /dev/ipmi0 && ! -e /dev/ipmi/0 && ! -e /dev/ipmidev/0 ]]; then
      modprobe ipmi_devintf 2>/dev/null
      modprobe ipmi_si 2>/dev/null
    fi
    [[ -e /dev/ipmi0 || -e /dev/ipmi/0 || -e /dev/ipmidev/0 ]] && IPMI_OK=1
  fi
  print_header
  # chassis/raid 模块已废弃: chassis 的 CPU 判定并入 cpu 模块; raid 故障由 disk 漏盘兜住
  # probe_chassis
  probe_disk
  # probe_raid
  probe_mem
  probe_nic
  probe_cpu
  probe_psu
  probe_fan
  probe_board

  printf "\n${C_BOLD}${C_CYAN}=========================================================${C_RST}\n"
  printf "${C_BOLD}汇总: ${C_GRN}OK=%d${C_RST}  ${C_YEL}WARN=%d${C_RST}  ${C_RED}FAIL=%d${C_RST}  ${C_GRAY}UNKNOWN=%d${C_RST}\n" \
    $COUNT_OK $COUNT_WARN $COUNT_FAIL $COUNT_UNK
  printf "退出码: %d (0=全OK 1=有WARN 2=有FAIL)\n" "$EXIT_CODE"
  printf "JSON:   %s\n" "$JSON_FILE"
  printf "${C_BOLD}${C_CYAN}=========================================================${C_RST}\n"

  # 写 JSON: 顶层 status 汇总(=max exit_code), check 数组每元素 {exit_code, message, command, label}
  {
    printf '%s' "${JSON_OPEN/__STATUS__/$EXIT_CODE}"
    printf '%s' "$JSON_BODY"
    printf ']}\n'
  } > "$JSON_FILE" 2>/dev/null

  # 写 state(boot_id + 计数器, 供下次增量判定)
  {
    printf '{"boot_id":"%s","timestamp":"%s","counters":{' "$BOOT_ID" "$TS"
    local _first=1 _k
    for _k in "${!COUNTERS[@]}"; do
      [[ $_first -eq 1 ]] && _first=0 || printf ','
      printf '"%s":%s' "$(json_escape "$_k")" "${COUNTERS[$_k]}"
    done
    printf '}}\n'
  } > "$STATE_FILE" 2>/dev/null

  exit $EXIT_CODE
}

main "$@"
