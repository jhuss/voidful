export LANG="en_US.UTF-8"
#export LC_TIME="es_ES.UTF-8"
#export LC_MONETARY="es_AR.UTF-8"
#export LC_NUMERIC="es_AR.UTF-8"
#export LC_MEASUREMENT="es_AR.UTF-8"
#export LC_PAPER="es_AR.UTF-8"

# User binaries and custom scripts
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) export PATH="$HOME/.local/bin:$PATH" ;;
esac

# Default applications
export EDITOR="nvim"
export VISUAL="nvim"
export TERMINAL="kitty"
export PAGER="less"
#export BROWSER="firefox"
export LESS="-R -i -M"
export MANPAGER="nvim +Man!"
