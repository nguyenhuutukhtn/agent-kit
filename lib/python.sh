# Resolve the Python interpreter for agent-kit scripts (sourced; bash 3.2).
# Order: AGENT_KIT_PYTHON if set, then the kit checkout's venv (release venv/ or repo .venv/),
# then python3 on PATH. The kit root comes from this file's own path, never from cwd.
if [[ -z ${AGENT_KIT_PYTHON:-} ]]; then
    _agent_kit_script="${BASH_SOURCE[1]:-}"
    case $_agent_kit_script in
        "" | environment) _agent_kit_script="${BASH_SOURCE[0]}" ;;
    esac
    case $_agent_kit_script in
        */*) ;;
        *) _agent_kit_script="$(pwd)/$_agent_kit_script" ;;
    esac
    _agent_kit_dir=""
    if _agent_kit_dir="$(cd -P "$(dirname "$_agent_kit_script")" 2>/dev/null && pwd)"; then
        _agent_kit_root="$(dirname "$_agent_kit_dir")"
    else
        _agent_kit_dir=""
        _agent_kit_root=""
    fi
    AGENT_KIT_PYTHON=python3
    if [[ -n $_agent_kit_root ]]; then
        for _agent_kit_candidate in \
            "$_agent_kit_root/venv/bin/python" \
            "$_agent_kit_root/.venv/bin/python" \
            "$_agent_kit_root/current/venv/bin/python"; do
            if [[ -x $_agent_kit_candidate ]]; then
                AGENT_KIT_PYTHON=$_agent_kit_candidate
                break
            fi
        done
    fi
    unset _agent_kit_script _agent_kit_dir _agent_kit_root _agent_kit_candidate
fi
export AGENT_KIT_PYTHON
