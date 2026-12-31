# Sourced first by every test/*.sh: tests never play sounds or show desktop notifications, whatever HOME/XDG_CONFIG_HOME
# they set later. A suite that tests agent-notify itself opts back in with AGENT_NOTIFY=1 and a fake player on PATH.
export AGENT_NOTIFY=0
export AGENT_KIT_JAIL=off
# The host repos.toml would move PM state of this checkout to a private hub; suites use their own (none by default).
export AGENT_KIT_REPOS=/nonexistent/agent-kit-repos.toml
# Installed wrappers export install locations; suites must see the checkout, not the host install.
for _agent_kit_var in AGENT_KIT_HOME AGENT_KIT_SOURCE AGENT_KIT_RELEASE AGENT_KIT_BIN_DIR AGENT_KIT_PYTHON AGENT_KIT_LIB AGENT_KIT_LIB_DIR AGENT_KIT_SHARE AGENT_KIT_UV; do
    unset "$_agent_kit_var"
done
unset _agent_kit_var
