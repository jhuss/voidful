#!/bin/zsh

# ─── PATH CONFIGURATION ───
# Automatically removes duplicates from the PATH variable in Zsh
typeset -U path PATH

# Adds more to PATH
export PATH="$HOME/.local/bin:$PATH"
export PATH="/usr/lib/qt6/bin:$PATH"

# ─── KITTY SHELL INTEGRATION ───
if [[ -n "$KITTY_INSTALLATION_DIR" ]]; then
    export KITTY_SHELL_INTEGRATION="enabled"
    autoload -Uz -- "$KITTY_INSTALLATION_DIR"/shell-integration/zsh/kitty-integration
    kitty-integration
    unfunction kitty-integration
fi

# ─── COMPLETE KEY MAPPING (ZLE) ───
# Force Emacs keymap even if EDITOR/VISUAL is set to nvim or vi
bindkey -e

# Remove '/' from WORDCHARS so Ctrl+W deletes path segments individually
WORDCHARS="${WORDCHARS/\/}"

typeset -g -A key
zmodload zsh/terminfo 2>/dev/null

# Register key codes from terminfo
key[Home]="${terminfo[khome]}"
key[End]="${terminfo[kend]}"
key[Delete]="${terminfo[kdch1]}"
key[Insert]="${terminfo[kich1]}"
key[PgUp]="${terminfo[kpp]}"
key[PgDn]="${terminfo[knp]}"
key[CtrlLeft]="${terminfo[kLFT5]}"
key[CtrlRight]="${terminfo[kRIT5]}"
key[ShiftTab]="${terminfo[kcbt]}"

# Bind standard editing keys
[[ -n "${key[Home]}"      ]] && bindkey -- "${key[Home]}"      beginning-of-line
[[ -n "${key[End]}"       ]] && bindkey -- "${key[End]}"       end-of-line
[[ -n "${key[Delete]}"    ]] && bindkey -- "${key[Delete]}"    delete-char
[[ -n "${key[Insert]}"    ]] && bindkey -- "${key[Insert]}"    overwrite-mode

# Bind word navigation (Ctrl+Left / Ctrl+Right) and reverse menu completion (Shift+Tab)
[[ -n "${key[CtrlLeft]}"  ]] && bindkey -- "${key[CtrlLeft]}"  backward-word
[[ -n "${key[CtrlRight]}" ]] && bindkey -- "${key[CtrlRight]}" forward-word
bindkey -- '^[[1;5D' backward-word
bindkey -- '^[[1;5C' forward-word
[[ -n "${key[ShiftTab]}"  ]] && bindkey -- "${key[ShiftTab]}"  reverse-menu-complete

# Bind PgUp and PgDn to prefix-based history search
[[ -n "${key[PgUp]}"      ]] && bindkey -- "${key[PgUp]}"      history-beginning-search-backward
[[ -n "${key[PgDn]}"      ]] && bindkey -- "${key[PgDn]}"      history-beginning-search-forward

# Ensure terminal keypad mode switching for ZLE
function zle-line-init() {
    (( $+terminfo[smkx] )) && echoti smkx
}
function zle-line-finish() {
    (( $+terminfo[rmkx] )) && echoti rmkx
}
zle -N zle-line-init
zle -N zle-line-finish

# ─── HISTORY CONFIGURATION ───
HISTFILE="$HOME/.zsh_history"
HISTSIZE=50000
SAVEHIST=50000
setopt EXTENDED_HISTORY
# Share history across active terminals and skip duplicates
setopt SHARE_HISTORY
setopt HIST_IGNORE_ALL_DUPS
setopt HIST_REDUCE_BLANKS

# ─── COMPLETION SYSTEM (zsh-completions) ───
# Initialize the native and advanced autocompletion system
autoload -Uz compinit
compinit

# Visual configuration of the tab menu
zstyle ':completion:*' menu select
zstyle ':completion:*' matcher-list 'm:{a-zA-Z}={A-Za-z}' # Ignore case

# ─── FZF INTEGRATION (CLI Fuzzy Finder) ───
# Configure fzf to use quick search commands if available
if command -v fzf >/dev/null 2>&1; then
    # Default options for a clean, CLI-native look
    export FZF_DEFAULT_OPTS="--height 40% --layout=reverse --border"

    # Enable fzf's official keyboard shortcuts (CTRL-R, CTRL-T, ALT-C)
    # On Void Linux, the integration scripts are located at this path:
    [ -f /usr/share/fzf/key-bindings.zsh ] && source /usr/share/fzf/key-bindings.zsh
    [ -f /usr/share/fzf/completion.zsh ] && source /usr/share/fzf/completion.zsh
fi

# ─── MINIMAL AND FAST PROMPT ───
# A clean, aesthetic, and CLI prompt
PROMPT='%F{green}%n%f@%F{blue}%m%f:%F{cyan}%~%f
%F{purple}❯%f '

# ─── PERSONAL ALIASES ───
alias ls='ls --color=auto'
alias ll='ls -lh'
alias la='ls -A'
alias grep='grep --color=auto'
#alias rm='gtrash put'
#alias trash='gtrash'

# ─── LOCAL PLUGINS (Installed via xbps) ───
# We load the plugins directly from system paths on Void Linux
# Order matters: syntax-highlighting always goes LAST.

[ -f /usr/share/zsh/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh ] && \
    source /usr/share/zsh/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh

[ -f /usr/share/zsh/plugins/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh ] && \
    source /usr/share/zsh/plugins/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh

