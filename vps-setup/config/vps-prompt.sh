# Permanent clean prompt: root@OddBoyXD
if [ -n "${BASH_VERSION:-}" ]; then
  export PS1="\[\033[01;32m\]\u@OddBoyXD\[\033[00m\]:\[\033[01;34m\]\w\[\033[00m\]\$ "
  case "${TERM:-}" in
    xterm*|rxvt*|screen*|tmux*)
      export PS1="\[\e]0;\u@OddBoyXD: \w\a\]${PS1}"
      ;;
  esac
fi
