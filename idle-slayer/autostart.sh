#!/bin/zsh
# autostart.sh — make the bot start at login: ./autostart.sh install (remove: ./autostart.sh uninstall).
#
# Installs the login agent ~/Library/LaunchAgents/com.aron.idleslayerbot.plist, which only opens
# Idle Slayer Bot.app (by bundle id: launchd itself can't read ~/Documents). The app then starts
# WebDriverAgent (retrying until an iPad is plugged in and unlocked), the watchdog and the taps/s
# logger, and the watchdog launches the game and restarts whatever stalls.
PLIST=$HOME/Library/LaunchAgents/com.aron.idleslayerbot.plist

case $1 in
  install)
    cat > $PLIST <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.aron.idleslayerbot</string>
  <key>ProgramArguments</key>
  <array><string>/usr/bin/open</string><string>-b</string><string>com.aron.idleslayerbot.panel</string></array>
  <key>RunAtLoad</key><true/>
</dict>
</plist>
EOF
    launchctl bootout gui/$(id -u)/com.aron.idleslayerbot 2>/dev/null
    launchctl bootstrap gui/$(id -u) $PLIST && echo "installed: opens Idle Slayer Bot at login ($PLIST)"
    ;;
  uninstall)
    launchctl bootout gui/$(id -u)/com.aron.idleslayerbot 2>/dev/null
    rm -f $PLIST; echo "removed (the bot, WebDriverAgent and the watchdog keep running until stopped)"
    ;;
  *) echo "usage: ./autostart.sh install | uninstall" ;;
esac
