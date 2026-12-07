#!/bin/zsh
# Keep the Mac awake with its lid closed only while the bot is running and not paused.
#   ./lidawake.sh install          once, asks for your password: lets this script switch
#                                  `pmset disablesleep` on and off (those two commands, nothing else)
#   ./lidawake.sh uninstall        takes that back, and lets the Mac sleep normally
#   ./lidawake.sh watch <pid> <PAUSED file>    what the bot starts; it ends with the bot
RULE=/etc/sudoers.d/idleslayerbot
now() { /usr/bin/pmset -g | awk '/SleepDisabled/{print $2}' }
set_to() { [[ "$(now)" == "$1" ]] || /usr/bin/sudo -n /usr/bin/pmset -a disablesleep $1 2>/dev/null }
case "$1" in
install)
    T=$(mktemp)
    echo "$USER ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1" > $T
    /usr/sbin/visudo -cf $T >/dev/null || { echo "bad rule, nothing installed"; rm -f $T; exit 1 }
    /usr/bin/sudo /usr/bin/install -o root -g wheel -m 0440 $T $RULE && echo "installed: the Mac now stays awake only while the bot runs"
    rm -f $T ;;
uninstall)
    /usr/bin/sudo /usr/bin/pmset -a disablesleep 0; /usr/bin/sudo /bin/rm -f $RULE; echo "removed" ;;
watch)
    pid=$2 paused=$3
    other() { pgrep -f "Contents/MacOS/isb run" | grep -qvx "$pid" }
    trap 'set_to 0; exit 0' TERM INT
    trap '' HUP
    while kill -0 $pid 2>/dev/null; do
        if [[ -e $paused ]]; then set_to 0; else set_to 1; fi
        sleep 5
    done
    sleep 20                          # (a restart: the new bot's own watcher takes over)
    other || set_to 0 ;;
*) sed -n 2,7p $0 ;;
esac
