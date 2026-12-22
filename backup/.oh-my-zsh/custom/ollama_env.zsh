#!/usr/bin/env zsh
# ==============================================================================
# Ollama Env Setup
#
# macOS 本地 Ollama 环境变量（OLLAMA_ORIGINS / OLLAMA_HOST）与可信 Origin 管理工具。
# 纯 zsh 实现，仅依赖 jq；配置默认 ~/.ollama-env/config.json。
#
#   ollama-env setup                  # 应用配置到 launchctl
#   ollama-env list                   # 查看配置与当前 launchd 值
#   ollama-env add-origin [origin]    # 添加可信 Origin（不带参数时交互）
#   ollama-env remove-origin [origin] # 删除可信 Origin（不带参数时交互）
#   ollama-env install-agent          # 安装登录 LaunchAgent
#   ollama-env uninstall-agent        # 卸载 LaunchAgent
#
# 别名：ollama-env-setup 与 ollama-env 等价。
# ==============================================================================

function _ollama_env_version() {
  print -r -- '0.1.0'
}

# ----------------------------- 输出辅助 --------------------------------------

function _ollama_env_out() {
  local code=$1; shift
  if [[ -t 1 ]]; then
    print -r -- $'\e['"${code}"'m'"$*"$'\e[0m'
  else
    print -r -- "$*"
  fi
}

function _ollama_env_err_out() {
  local code=$1; shift
  if [[ -t 2 ]]; then
    print -ru2 -r -- $'\e['"${code}"'m'"$*"$'\e[0m'
  else
    print -ru2 -r -- "$*"
  fi
}

function _ollama_env_ok()   { _ollama_env_out 32 "✅ $*"; }
function _ollama_env_dim()  { _ollama_env_out 2  "$*"; }
function _ollama_env_cyan() { _ollama_env_out 36 "$*"; }
function _ollama_env_bold() { _ollama_env_out 1  "$*"; }
function _ollama_env_warn() { _ollama_env_err_out 33 "⚠️  $*"; }
function _ollama_env_err()  { _ollama_env_err_out 31 "❌ $*"; }
function _ollama_env_info() { _ollama_env_out 2  "ℹ️  $*"; }

function _ollama_env_trim() {
  local value=$1
  value=${value#"${value%%[![:space:]]*}"}
  value=${value%"${value##*[![:space:]]}"}
  print -r -- "$value"
}

function _ollama_env_usage() {
  cat <<'EOF'
macOS 本地 Ollama 环境变量与可信 Origin 管理工具

Usage: ollama-env [--config <path>] <command> [args]
       ollama-env-setup [--config <path>] <command> [args]

Commands:
  setup                           读取配置并通过 launchctl setenv 应用 OLLAMA_ORIGINS / OLLAMA_HOST
  list                            查看当前配置的可信 Origin 列表
  add-origin, add [origin]        添加可信 Origin（不传参数时交互式输入）
  remove-origin, remove [origin]  删除指定 Origin（不传参数时交互式选择）
  install-agent                   安装 LaunchAgent，登录后自动执行 setup（持久化）
  uninstall-agent                 移除 LaunchAgent
  help                            显示帮助

Options:
  --config <path>   指定配置文件路径（默认 ~/.ollama-env/config.json）
  -h, --help        显示帮助
  -v, --version     显示版本
EOF
}

# ----------------------------- 配置路径与校验 ---------------------------------

function _ollama_env_resolve_config_path() {
  local cli_path=$1 raw
  if [[ -n $cli_path ]]; then
    raw=$cli_path
  elif [[ -n $OLLAMA_ENV_CONFIG ]]; then
    raw=$OLLAMA_ENV_CONFIG
  else
    raw="$HOME/.ollama-env/config.json"
  fi
  if [[ $raw == '~' ]]; then
    raw=$HOME
  elif [[ $raw == '~/'* ]]; then
    raw="$HOME/${raw#'~/'}"
  fi
  print -r -- "${raw:a}"
}

function _ollama_env_assert_macos() {
  if [[ $OSTYPE != darwin* ]]; then
    _ollama_env_err '本工具仅支持 macOS（依赖 launchctl 与 LaunchAgent）。'
    return 1
  fi
}

function _ollama_env_normalize_host() {
  local value
  value=$(_ollama_env_trim "$1")
  if [[ -z $value ]]; then
    print -r -- '127.0.0.1'
    return 0
  fi

  local re='^(127\.0\.0\.1|0\.0\.0\.0)(:([0-9]{1,5}))?$'
  if [[ ! $value =~ $re ]]; then
    _ollama_env_err "OLLAMA_HOST 仅支持 127.0.0.1 或 0.0.0.0（可选端口），当前值不合法：$value"
    return 1
  fi

  local port=$match[3]
  if [[ -n $port ]] && (( 10#$port < 1 || 10#$port > 65535 )); then
    _ollama_env_err "OLLAMA_HOST 端口必须在 1-65535 之间：$value"
    return 1
  fi

  print -r -- "$value"
}

function _ollama_env_normalize_origin() {
  local raw
  raw=$(_ollama_env_trim "$1")

  if [[ -z $raw ]]; then
    _ollama_env_err 'Origin 不能为空。'
    return 1
  fi

  if [[ $raw == *'*'* ]]; then
    _ollama_env_err '安全限制：禁止使用 "*" 或包含 * 的通配符作为 Origin。请填写明确的地址，例如 http://localhost:5173。'
    return 1
  fi

  if [[ $raw == *[[:space:]]* ]]; then
    _ollama_env_err "Origin 格式不合法（不能包含空白字符）：$raw"
    return 1
  fi

  local scheme
  local lower=${raw:l}
  if [[ $lower == http://* ]]; then
    scheme=http
  elif [[ $lower == https://* ]]; then
    scheme=https
  else
    _ollama_env_err "Origin 仅支持 http / https 协议：$raw"
    return 1
  fi

  local rest=${raw#*://}
  if [[ $rest == *'?'* || $rest == *'#'* ]]; then
    _ollama_env_err "Origin 不能包含查询参数或 hash：$raw"
    return 1
  fi

  local authority=${rest%%/*}
  local url_suffix=${rest#"$authority"}
  if [[ -n $url_suffix && $url_suffix != '/' ]]; then
    _ollama_env_err "Origin 不能包含路径：$raw"
    return 1
  fi

  if [[ $authority == *@* ]]; then
    _ollama_env_err "Origin 不能包含用户名或密码：$raw"
    return 1
  fi

  local hostpart port='' ipv6=0
  if [[ $authority == '['* ]]; then
    ipv6=1
    hostpart=${authority#'['}
    hostpart=${hostpart%%']'*}
    local after=${authority#*']'}
    if [[ -n $after ]]; then
      if [[ $after == :* ]]; then
        port=${after#:}
      else
        _ollama_env_err "Origin 不是合法的 URL：$raw"
        return 1
      fi
    fi
    if [[ $hostpart != *:* || $hostpart == *[^0-9A-Fa-f:.]* ]]; then
      _ollama_env_err "Origin 不是合法的 URL：$raw"
      return 1
    fi
    hostpart=${hostpart:l}
  else
    if [[ $authority == *:* ]]; then
      hostpart=${authority%%:*}
      port=${authority#*:}
      if [[ $port == *:* ]]; then
        _ollama_env_err "Origin 不是合法的 URL：$raw"
        return 1
      fi
    else
      hostpart=$authority
    fi
    if [[ -z $hostpart || $hostpart == *[^A-Za-z0-9._-]* ]]; then
      _ollama_env_err "Origin 不是合法的 URL：$raw"
      return 1
    fi
    hostpart=${hostpart:l}
  fi

  if [[ -n $port ]]; then
    if [[ ! $port =~ '^[0-9]{1,5}$' ]]; then
      _ollama_env_err "Origin 不是合法的 URL：$raw"
      return 1
    fi
    if (( 10#$port < 1 || 10#$port > 65535 )); then
      _ollama_env_err "Origin 端口必须在 1-65535 之间：$raw"
      return 1
    fi
    port=$(( 10#$port ))
  fi
  if [[ $scheme == http && $port == 80 ]]; then port=''; fi
  if [[ $scheme == https && $port == 443 ]]; then port=''; fi

  if (( ipv6 )); then
    print -r -- "${scheme}://[${hostpart}]${port:+:$port}"
  else
    print -r -- "${scheme}://${hostpart}${port:+:$port}"
  fi
}

# 规范化整个 origins 数组，结果写入全局 _OLLAMA_ENV_ORIGINS
function _ollama_env_normalize_origins() {
  local -a input=("$@") out=() item
  local norm existing
  for item in "${input[@]}"; do
    norm=$(_ollama_env_normalize_origin "$item") || return 1
    [[ -z $norm ]] && continue
    local exists=0
    for existing in "${out[@]}"; do
      if [[ $existing == "$norm" ]]; then
        exists=1
        break
      fi
    done
    (( exists )) || out+=("$norm")
  done
  _OLLAMA_ENV_ORIGINS=("${out[@]}")
}

# ----------------------------- 配置解析 --------------------------------------

function _ollama_env_require_jq() {
  command -v jq >/dev/null 2>&1 && return 0
  _ollama_env_err '需要 jq 来读写配置文件，请先安装：brew install jq'
  return 1
}

function _ollama_env_default_config() {
  _OLLAMA_ENV_CFG_HOST='127.0.0.1'
  _OLLAMA_ENV_CFG_ORIGINS=(
    'http://localhost:5173'
    'http://127.0.0.1:5173'
    'http://localhost:4173'
    'http://127.0.0.1:4173'
    'http://localhost:3000'
    'http://127.0.0.1:3000'
  )
}

function _ollama_env_load_config() {
  local config_path=$1 create_if_missing=${2:-1}
  _ollama_env_require_jq || return 1

  if [[ ! -f $config_path ]]; then
    if (( ! create_if_missing )); then
      _ollama_env_err "配置文件不存在：$config_path"
      return 1
    fi
    _ollama_env_default_config
    _ollama_env_save_config "$config_path" || return 1
    return 0
  fi

  local invalid
  if ! invalid=$(command jq -r '
    if type != "object" then "配置内容必须是对象，例如：{ \"origins\": [], \"host\": \"127.0.0.1\" }"
    elif (has("host") and ((.host | type) != "string")) then "配置字段 host 必须是字符串（127.0.0.1 或 0.0.0.0）。"
    elif (has("origins") and ((.origins | type) != "array" or (.origins | map(type) | any(. != "string")))) then "配置字段 origins 必须是字符串数组。"
    else "" end' "$config_path" 2>&1); then
    _ollama_env_err "配置文件解析失败（${config_path}）：${invalid}"
    return 1
  fi
  if [[ -n $invalid ]]; then
    _ollama_env_err "$invalid"
    return 1
  fi

  local host='127.0.0.1'
  local raw_host
  raw_host=$(command jq -r 'if has("host") then .host else "" end' "$config_path")
  if [[ -n $raw_host ]]; then
    host=$(_ollama_env_normalize_host "$raw_host") || return 1
  fi

  local -a origins=()
  if [[ $(command jq -r 'has("origins")' "$config_path") == true ]]; then
    local -a raw_origins=()
    local item
    while IFS= read -r item; do
      raw_origins+=("$item")
    done < <(command jq -r '.origins[]' "$config_path")
    _ollama_env_normalize_origins "${raw_origins[@]}" || return 1
    origins=("${_OLLAMA_ENV_ORIGINS[@]}")
  else
    _ollama_env_default_config
    origins=("${_OLLAMA_ENV_CFG_ORIGINS[@]}")
  fi

  _OLLAMA_ENV_CFG_HOST=$host
  _OLLAMA_ENV_CFG_ORIGINS=("${origins[@]}")
}

function _ollama_env_save_config() {
  local config_path=$1
  local dir=${config_path:h}
  local tmp="${config_path}.$$.tmp"

  _ollama_env_require_jq || return 1

  if ! command mkdir -p -m 700 -- "$dir"; then
    _ollama_env_err "无法创建配置目录：$dir"
    return 1
  fi

  if ! command jq -n --arg host "$_OLLAMA_ENV_CFG_HOST" \
      '{origins: $ARGS.positional, host: $host}' \
      --args "${_OLLAMA_ENV_CFG_ORIGINS[@]}" >| "$tmp"; then
    _ollama_env_err "无法写入配置文件：$config_path"
    command rm -f -- "$tmp"
    return 1
  fi

  if ! command chmod 600 "$tmp" || ! command mv -f -- "$tmp" "$config_path"; then
    _ollama_env_err "无法保存配置文件：$config_path"
    command rm -f -- "$tmp"
    return 1
  fi
}

# ----------------------------- launchctl / LaunchAgent -----------------------

function _ollama_env_run_launchctl() {
  local out rc
  out=$(command launchctl "$@" 2>&1)
  rc=$?
  if (( rc != 0 )); then
    _ollama_env_err "launchctl $* 执行失败（退出码 ${rc}）：${out:-未知错误}"
    return 1
  fi
  [[ -n $out ]] && print -r -- "$out"
  return 0
}

function _ollama_env_launchctl_allow_fail() {
  command launchctl "$@" >/dev/null 2>&1
}

function _ollama_env_get_launchctl_env() {
  local value
  value=$(command launchctl getenv "$1" 2>/dev/null) || return 1
  [[ -n $value ]] || return 1
  print -r -- "$value"
}

function _ollama_env_apply_environment() {
  _ollama_env_assert_macos || return 1
  _OLLAMA_ENV_APPLIED_ORIGINS=${(j:,:)_OLLAMA_ENV_CFG_ORIGINS}
  _OLLAMA_ENV_APPLIED_HOST=$_OLLAMA_ENV_CFG_HOST

  _ollama_env_run_launchctl setenv OLLAMA_ORIGINS "$_OLLAMA_ENV_APPLIED_ORIGINS" || return 1
  _ollama_env_run_launchctl setenv OLLAMA_HOST "$_OLLAMA_ENV_APPLIED_HOST" || return 1
}

function _ollama_env_launch_agent_label() { print -r -- 'com.ollama-env-setup'; }
function _ollama_env_plist_path() {
  print -r -- "$HOME/Library/LaunchAgents/com.ollama-env-setup.plist"
}
function _ollama_env_logs_dir() { print -r -- "$HOME/.ollama-env/logs"; }

function _ollama_env_xml_escape() {
  local value=$1
  value=${value//&/&amp;}
  value=${value//</&lt;}
  value=${value//>/&gt;}
  value=${value//\"/&quot;}
  value=${value//\'/&apos;}
  print -r -- "$value"
}

function _ollama_env_script_path() {
  # 本文件绝对路径：%x 在函数内指向定义该函数的文件
  print -r -- "${${(%):-%x}:A}"
}

function _ollama_env_build_plist() {
  local config_path=$1
  local script_path=$(_ollama_env_script_path)
  local logs_dir=$(_ollama_env_logs_dir)
  local stdout_path="${logs_dir}/launchagent.out.log"
  local stderr_path="${logs_dir}/launchagent.err.log"
  local -a args=('/bin/zsh' "$script_path" 'setup' '--config' "$config_path")

  print -r -- '<?xml version="1.0" encoding="UTF-8"?>'
  print -r -- '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
  print -r -- '<plist version="1.0">'
  print -r -- '<dict>'
  print -r -- '  <key>Label</key>'
  print -r -- "  <string>$(_ollama_env_launch_agent_label)</string>"
  print -r -- '  <key>ProgramArguments</key>'
  print -r -- '  <array>'
  local arg
  for arg in "${args[@]}"; do
    print -r -- "    <string>$(_ollama_env_xml_escape "$arg")</string>"
  done
  print -r -- '  </array>'
  print -r -- '  <key>RunAtLoad</key>'
  print -r -- '  <true/>'
  print -r -- '  <key>LimitLoadToSessionType</key>'
  print -r -- '  <string>Aqua</string>'
  print -r -- '  <key>StandardOutPath</key>'
  print -r -- "  <string>$(_ollama_env_xml_escape "$stdout_path")</string>"
  print -r -- '  <key>StandardErrorPath</key>'
  print -r -- "  <string>$(_ollama_env_xml_escape "$stderr_path")</string>"
  print -r -- '</dict>'
  print -r -- '</plist>'
}

function _ollama_env_install_launch_agent() {
  local config_path=$1
  local label=$(_ollama_env_launch_agent_label)
  local plist_path=$(_ollama_env_plist_path)
  local logs_dir=$(_ollama_env_logs_dir)
  local uid=${UID:-$(id -u)}

  command mkdir -p -m 755 -- "${plist_path:h}" || {
    _ollama_env_err "无法创建 LaunchAgents 目录：${plist_path:h}"
    return 1
  }
  command mkdir -p -m 700 -- "$logs_dir" || {
    _ollama_env_err "无法创建日志目录：$logs_dir"
    return 1
  }

  _ollama_env_launchctl_allow_fail bootout "gui/${uid}" "$plist_path"
  _ollama_env_launchctl_allow_fail bootout "gui/${uid}/${label}"

  if ! _ollama_env_build_plist "$config_path" >| "$plist_path"; then
    _ollama_env_err "无法写入 LaunchAgent：$plist_path"
    return 1
  fi

  local bootstrap_out
  bootstrap_out=$(command launchctl bootstrap "gui/${uid}" "$plist_path" 2>&1)
  if (( $? != 0 )); then
    # 兼容较老的 macOS：bootstrap 不可用时回退到 load -w。
    if ! _ollama_env_run_launchctl load -w "$plist_path" >/dev/null; then
      _ollama_env_err "加载 LaunchAgent 失败：${bootstrap_out:-未知错误}"
      return 1
    fi
  fi

  return 0
}

function _ollama_env_uninstall_launch_agent() {
  local label=$(_ollama_env_launch_agent_label)
  local plist_path=$(_ollama_env_plist_path)
  local uid=${UID:-$(id -u)}

  _ollama_env_launchctl_allow_fail bootout "gui/${uid}" "$plist_path"
  _ollama_env_launchctl_allow_fail bootout "gui/${uid}/${label}"

  if [[ -f $plist_path ]]; then
    command rm -f -- "$plist_path"
    return 0
  fi
  return 1
}

# ----------------------------- 命令实现 --------------------------------------

function _ollama_env_print_lan_warning() {
  local host=$1
  [[ $host == 0.0.0.0* ]] || return 0
  _ollama_env_warn '安全警告：OLLAMA_HOST=0.0.0.0 会让 Ollama 监听所有网络接口（包括局域网），局域网内的其他设备可以访问 Ollama API。请确认当前网络可信，否则请改回 127.0.0.1。'
}

function _ollama_env_print_origins() {
  local -a origins=("$@")
  local i
  if (( ${#origins} == 0 )); then
    print -r -- "  $(_ollama_env_dim '（空）')"
    return 0
  fi
  for (( i = 1; i <= ${#origins}; i++ )); do
    print -r -- "  $(_ollama_env_dim "${i}.") $(_ollama_env_cyan "${origins[$i]}")"
  done
}

function _ollama_env_print_restart_reminder() {
  local cli='ollama-env'
  print -r -- ''
  _ollama_env_bold '请完全退出 Ollama 应用后重新打开，新的环境变量才会生效：'
  print -r -- '  1. 点击菜单栏 Ollama 图标 → Quit Ollama'
  print -r -- '  2. 确认活动监视器中没有残留的 Ollama / ollama serve 进程'
  print -r -- '  3. 重新打开 Ollama 应用'
  _ollama_env_dim "提示：可用 \`launchctl getenv OLLAMA_ORIGINS\` 检查 launchd 中的值。"
}

function _ollama_env_print_setup_hint() {
  _ollama_env_dim '提示：执行 `ollama-env setup` 可将新配置应用到 launchctl。'
}

function _ollama_env_cmd_setup() {
  local config_path=$1
  _ollama_env_assert_macos || return 1
  _ollama_env_load_config "$config_path" 1 || return 1
  _ollama_env_print_lan_warning "$_OLLAMA_ENV_CFG_HOST"

  if (( ${#_OLLAMA_ENV_CFG_ORIGINS} == 0 )); then
    _ollama_env_warn '当前可信 Origins 白名单为空，浏览器请求 Ollama 将无法通过 CORS。'
  fi

  _ollama_env_apply_environment || return 1

  _ollama_env_dim "配置文件：${config_path}"
  _ollama_env_ok '已通过 launchctl setenv 应用 Ollama 环境变量：'
  print -r -- "   OLLAMA_ORIGINS=$(_ollama_env_cyan "$_OLLAMA_ENV_APPLIED_ORIGINS")"
  print -r -- "   OLLAMA_HOST=$(_ollama_env_cyan "$_OLLAMA_ENV_APPLIED_HOST")"
  _ollama_env_print_restart_reminder
}

function _ollama_env_cmd_list() {
  local config_path=$1
  _ollama_env_load_config "$config_path" 1 || return 1

  _ollama_env_bold "配置文件：${config_path}"
  print -r -- "OLLAMA_HOST=$(_ollama_env_cyan "$_OLLAMA_ENV_CFG_HOST")"
  _ollama_env_print_lan_warning "$_OLLAMA_ENV_CFG_HOST"
  _ollama_env_bold "可信 Origins（${#_OLLAMA_ENV_CFG_ORIGINS}）："
  _ollama_env_print_origins "${_OLLAMA_ENV_CFG_ORIGINS[@]}"
  print -r -- ''
  _ollama_env_bold 'OLLAMA_ORIGINS 将设置为：'
  local origins_value=${(j:,:)_OLLAMA_ENV_CFG_ORIGINS}
  if [[ -n $origins_value ]]; then
    print -r -- "  $(_ollama_env_cyan "$origins_value")"
  else
    print -r -- "  $(_ollama_env_cyan '（空字符串）')"
  fi

  if [[ $OSTYPE == darwin* ]]; then
    local current_origins current_host
    current_origins=$(_ollama_env_get_launchctl_env OLLAMA_ORIGINS)
    current_host=$(_ollama_env_get_launchctl_env OLLAMA_HOST)
    print -r -- ''
    _ollama_env_bold '当前 launchd 中的值（仅供参考）：'
    print -r -- "  OLLAMA_ORIGINS=${current_origins:-$(_ollama_env_dim '（未设置）')}"
    print -r -- "  OLLAMA_HOST=${current_host:-$(_ollama_env_dim '（未设置）')}"
  fi
}

function _ollama_env_origin_exists() {
  local target=$1 existing
  for existing in "${_OLLAMA_ENV_CFG_ORIGINS[@]}"; do
    [[ $existing == "$target" ]] && return 0
  done
  return 1
}

function _ollama_env_save_and_report() {
  local config_path=$1 message=$2
  _ollama_env_save_config "$config_path" || return 1
  _ollama_env_ok "$message"
  _ollama_env_bold "当前可信 Origins（${#_OLLAMA_ENV_CFG_ORIGINS}）："
  _ollama_env_print_origins "${_OLLAMA_ENV_CFG_ORIGINS[@]}"
  _ollama_env_print_setup_hint
}

function _ollama_env_cmd_add_origin() {
  local config_path=$1 raw_origin=$2 arg_provided=${3:-0}
  _ollama_env_load_config "$config_path" 1 || return 1

  local normalized
  if (( arg_provided )); then
    normalized=$(_ollama_env_normalize_origin "$raw_origin") || return 1
    if _ollama_env_origin_exists "$normalized"; then
      _ollama_env_dim "ℹ️ Origin 已存在，无需重复添加：${normalized}"
      return 0
    fi
  else
    if [[ ! -t 0 ]]; then
      _ollama_env_err '当前不是交互式终端。请直接指定 Origin，例如：ollama-env add-origin http://localhost:5173'
      return 1
    fi

    local input
    while true; do
      print -n -r -- '请输入要添加的 Origin（例如 http://localhost:5173，直接回车取消）：'
      if ! IFS= read -r input; then
        print -r -- ''
        _ollama_env_dim '已取消。'
        return 0
      fi
      input=$(_ollama_env_trim "$input")
      if [[ -z $input ]]; then
        _ollama_env_dim '已取消。'
        return 0
      fi
      if ! normalized=$(_ollama_env_normalize_origin "$input"); then
        continue
      fi
      if _ollama_env_origin_exists "$normalized"; then
        _ollama_env_warn "该 Origin 已存在：${normalized}，请重新输入或直接回车取消。"
        continue
      fi
      break
    done
  fi

  _OLLAMA_ENV_CFG_ORIGINS+=("$normalized")
  _ollama_env_save_and_report "$config_path" "已添加可信 Origin：${normalized}"
}

function _ollama_env_cmd_remove_origin() {
  local config_path=$1 raw_origin=$2 arg_provided=${3:-0}
  _ollama_env_load_config "$config_path" 1 || return 1

  if (( ${#_OLLAMA_ENV_CFG_ORIGINS} == 0 )); then
    _ollama_env_dim 'ℹ️ 当前可信 Origins 列表为空，无需删除。'
    return 0
  fi

  local target='' normalized
  if (( arg_provided )); then
    normalized=$(_ollama_env_normalize_origin "$raw_origin") || return 1
    if ! _ollama_env_origin_exists "$normalized"; then
      _ollama_env_err "未找到要删除的 Origin：${normalized}"
      return 1
    fi
    target=$normalized
  else
    if [[ ! -t 0 ]]; then
      _ollama_env_err '当前不是交互式终端。请直接指定 Origin，例如：ollama-env remove-origin http://localhost:5173'
      return 1
    fi

    _ollama_env_bold '当前可信 Origins：'
    _ollama_env_print_origins "${_OLLAMA_ENV_CFG_ORIGINS[@]}"

    local input index
    while true; do
      print -n -r -- '请输入要删除的编号或 Origin（直接回车取消）：'
      if ! IFS= read -r input; then
        print -r -- ''
        _ollama_env_dim '已取消。'
        return 0
      fi
      input=$(_ollama_env_trim "$input")
      if [[ -z $input ]]; then
        _ollama_env_dim '已取消。'
        return 0
      fi
      if [[ $input =~ '^[0-9]+$' ]]; then
        index=$(( 10#$input - 1 ))
        if (( index < 0 || index >= ${#_OLLAMA_ENV_CFG_ORIGINS} )); then
          _ollama_env_err "编号超出范围（1-${#_OLLAMA_ENV_CFG_ORIGINS}）：${input}"
          continue
        fi
        target=${_OLLAMA_ENV_CFG_ORIGINS[$(( index + 1 ))]}
        break
      fi
      if ! normalized=$(_ollama_env_normalize_origin "$input"); then
        continue
      fi
      if ! _ollama_env_origin_exists "$normalized"; then
        _ollama_env_err "未找到要删除的 Origin：${normalized}"
        continue
      fi
      target=$normalized
      break
    done
  fi

  local -a remaining=()
  local existing
  for existing in "${_OLLAMA_ENV_CFG_ORIGINS[@]}"; do
    [[ $existing == "$target" ]] || remaining+=("$existing")
  done
  _OLLAMA_ENV_CFG_ORIGINS=("${remaining[@]}")

  _ollama_env_save_and_report "$config_path" "已删除可信 Origin：${target}"
}

function _ollama_env_cmd_install_agent() {
  local config_path=$1
  _ollama_env_assert_macos || return 1
  _ollama_env_load_config "$config_path" 1 || return 1
  _ollama_env_print_lan_warning "$_OLLAMA_ENV_CFG_HOST"

  if (( ${#_OLLAMA_ENV_CFG_ORIGINS} == 0 )); then
    _ollama_env_warn '当前可信 Origins 白名单为空，浏览器请求 Ollama 将无法通过 CORS。'
  fi

  _ollama_env_install_launch_agent "$config_path" || return 1
  _ollama_env_apply_environment || return 1

  local label=$(_ollama_env_launch_agent_label)
  local plist_path=$(_ollama_env_plist_path)
  _ollama_env_ok "已生成 LaunchAgent：${plist_path}"
  print -r -- "   Label：${label}"
  print -r -- "   Shell：/bin/zsh"
  print -r -- "   脚本：$(_ollama_env_script_path)"
  _ollama_env_ok '已加载 LaunchAgent，下次登录会自动执行 setup 应用配置。'
  _ollama_env_ok "已立即应用：OLLAMA_ORIGINS=${_OLLAMA_ENV_APPLIED_ORIGINS}"
  _ollama_env_ok "已立即应用：OLLAMA_HOST=${_OLLAMA_ENV_APPLIED_HOST}"
  _ollama_env_dim "日志目录：$(_ollama_env_logs_dir)"
  _ollama_env_print_restart_reminder
}

function _ollama_env_cmd_uninstall_agent() {
  _ollama_env_assert_macos || return 1
  local plist_path=$(_ollama_env_plist_path)

  if _ollama_env_uninstall_launch_agent; then
    _ollama_env_ok "已卸载 LaunchAgent：${plist_path}"
  else
    _ollama_env_dim "ℹ️ 未找到已安装的 LaunchAgent：${plist_path}"
  fi

  print -r -- ''
  print -r -- '当前 launchd 中已设置的环境变量不会被自动清除；如需立即清理可执行：'
  print -r -- "  $(_ollama_env_cyan 'launchctl unsetenv OLLAMA_ORIGINS')"
  print -r -- "  $(_ollama_env_cyan 'launchctl unsetenv OLLAMA_HOST')"
  _ollama_env_dim '提示：重新登录后 launchd 环境也会恢复为系统初始状态。'
  _ollama_env_dim "plist 路径：${plist_path}"
}

# ----------------------------- 入口 ------------------------------------------

function ollama-env() {
  local config_arg=''
  local -a rest=()

  while (( $# )); do
    case $1 in
      --config)
        if (( $# < 2 )); then
          _ollama_env_err '--config 需要一个路径参数'
          return 1
        fi
        config_arg=$2
        shift 2
        ;;
      --config=*)
        config_arg=${1#--config=}
        shift
        ;;
      -h|--help)
        _ollama_env_usage
        return 0
        ;;
      -v|--version)
        _ollama_env_version
        return 0
        ;;
      --)
        shift
        rest+=("$@")
        break
        ;;
      -*)
        _ollama_env_err "未知选项：$1"
        _ollama_env_usage >&2
        return 1
        ;;
      *)
        rest+=("$1")
        shift
        ;;
    esac
  done

  local cmd=${rest[1]:-}
  local arg=${rest[2]:-}
  local arg_provided=0
  (( ${#rest} >= 2 )) && arg_provided=1
  local config_path

  case $cmd in
    ''|help)
      _ollama_env_usage
      return 0
      ;;
    setup|list|add-origin|add|remove-origin|remove|install-agent|uninstall-agent)
      config_path=$(_ollama_env_resolve_config_path "$config_arg")
      ;;
    *)
      _ollama_env_err "未知命令：${cmd}"
      _ollama_env_usage >&2
      return 1
      ;;
  esac

  local rc=0
  case $cmd in
    setup)           _ollama_env_cmd_setup "$config_path"; rc=$? ;;
    list)            _ollama_env_cmd_list "$config_path"; rc=$? ;;
    add-origin|add)  _ollama_env_cmd_add_origin "$config_path" "$arg" "$arg_provided"; rc=$? ;;
    remove-origin|remove) _ollama_env_cmd_remove_origin "$config_path" "$arg" "$arg_provided"; rc=$? ;;
    install-agent)   _ollama_env_cmd_install_agent "$config_path"; rc=$? ;;
    uninstall-agent) _ollama_env_cmd_uninstall_agent "$config_path"; rc=$? ;;
  esac
  return $rc
}

function ollama-env-setup() {
  ollama-env "$@"
}

# 直接执行该文件时（如 LaunchAgent 的 ProgramArguments）运行 CLI，
# 被 oh-my-zsh / source 加载时只定义函数。
if [[ $ZSH_EVAL_CONTEXT == toplevel ]]; then
  ollama-env "$@"
fi
