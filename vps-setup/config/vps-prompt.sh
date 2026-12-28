# Permanent prompt: root@OddBoyXD (default plain color, no green/blue override)
if [ -n "${BASH_VERSION:-}" ]; then
  export PS1="\u@OddBoyXD:\w\$ "
  case "${TERM:-}" in
    xterm*|rxvt*|screen*|tmux*)
      export PS1="\[\e]0;\u@OddBoyXD: \w\a\]${PS1}"
      ;;
  esac
fi
