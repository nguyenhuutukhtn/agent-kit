# Sourced first by every test/*.sh: tests never play sounds or show desktop notifications, whatever HOME/XDG_CONFIG_HOME
# they set later. A suite that tests agent-notify itself opts back in with AGENT_NOTIFY=1 and a fake player on PATH.
export AGENT_NOTIFY=0
export AGENT_KIT_JAIL=off
