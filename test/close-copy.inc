result "report copy cleans failed rename and keeps normal copy" python3 - "$HERE" <<'PY'
import contextlib
import importlib.util
import io
import os
import sys
import tempfile

repo = sys.argv[1]
spec = importlib.util.spec_from_file_location("close", os.path.join(repo, "lib", "close.py"))
close = importlib.util.module_from_spec(spec)
spec.loader.exec_module(close)
with tempfile.TemporaryDirectory() as root:
    tree = os.path.join(root, "tree")
    pm_dir = os.path.join(root, "pm")
    os.makedirs(os.path.join(tree, "build", "reports"))
    source = os.path.join(tree, "build", "reports", "R1.md")
    with open(source, "wb") as handle:
        handle.write(b"report body\n")

    target_dir = os.path.join(pm_dir, "reports")
    original_replace = close.os.replace
    def fail_replace(_source, _target):
        raise OSError("forced rename failure")
    close.os.replace = fail_replace
    try:
        with contextlib.redirect_stdout(io.StringIO()):
            close.copy_report([tree], pm_dir, os.path.join(root, "main"), "R1")
        raise AssertionError("copy_report did not re-raise rename failure")
    except OSError as error:
        assert str(error) == "forced rename failure", error
    finally:
        close.os.replace = original_replace
    assert not [name for name in os.listdir(target_dir) if name.startswith(".report-")]
    output = io.StringIO()
    with contextlib.redirect_stdout(output):
        close.copy_report([tree], pm_dir, os.path.join(root, "main"), "R1")
    target = os.path.join(target_dir, "R1.md")
    assert open(target, "rb").read() == b"report body\n"
    assert output.getvalue() == "report: " + target + "\n", output.getvalue()
PY
