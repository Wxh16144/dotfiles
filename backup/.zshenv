. "$HOME/.cargo/env"

# brew-file: 按硬件角色选择设备 Brewfile（有内置电池 = MacBook，无内置电池 = Mac mini）
# 不依赖 hostname，hostname 改名或 restore 到新机器都不会失效；可手动设置 HOMEBREW_BREWFILE 覆盖
if [[ "$(uname -s)" == "Darwin" ]] && [[ -z "${HOMEBREW_BREWFILE:-}" ]]; then
  if pmset -g batt 2>/dev/null | grep -q InternalBattery; then
    export HOMEBREW_BREWFILE_PROFILE=macbook
  else
    export HOMEBREW_BREWFILE_PROFILE=mini
  fi
  export HOMEBREW_BREWFILE="$HOME/.config/brewfile/Brewfile.$HOMEBREW_BREWFILE_PROFILE"
fi
