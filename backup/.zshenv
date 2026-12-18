. "$HOME/.cargo/env"

export ZSH="${ZSH:-$HOME/.oh-my-zsh}"
export ZSH_CUSTOM="${ZSH_CUSTOM:-$ZSH/custom}"

# 公开环境定义（纯 export；交互副作用内部判断），保证所有 zsh（含非交互）都可用
[[ -s "$ZSH_CUSTOM/custom_env.zsh" ]] && source "$ZSH_CUSTOM/custom_env.zsh"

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
