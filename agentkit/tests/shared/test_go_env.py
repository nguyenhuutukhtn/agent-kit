"""Unit tests for shared Go offline/jail env, host warming, credential boundary, and chain --go."""

from __future__ import annotations

import glob
import importlib.util
import json
import os
import shutil
import subprocess
import tempfile
import unittest
import zipfile
from typing import Any

from agentkit.shared import go_env

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))


def _find_real_go() -> str | None:
    """Locate a non-shim host Go binary without invoking interactive mise prompts."""
    candidates: list[str] = []
    real_home = os.environ.get("AGENT_REAL_HOME") or os.path.expanduser("~")
    mise_data = os.environ.get("MISE_DATA_DIR") or os.path.join(real_home, ".local", "share", "mise")
    candidates.extend(sorted(glob.glob(os.path.join(mise_data, "installs", "go", "*", "bin", "go")), reverse=True))
    path_go = shutil.which("go")
    if path_go and "/mise/shims/" not in path_go:
        candidates.append(path_go)
    candidates.extend(["/usr/local/go/bin/go", "/usr/bin/go"])
    for candidate in candidates:
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def _write_fake_private_module(host_cache: str, module_path: str, version: str) -> None:
    """Populate a local file:// Go module download cache for an invented private module."""
    download_dir = os.path.join(host_cache, "cache", "download", *module_path.split("/"), "@v")
    os.makedirs(download_dir, exist_ok=True)
    with open(os.path.join(download_dir, f"{version}.info"), "w", encoding="utf-8") as handle:
        json.dump({"Version": version, "Time": "2026-01-01T00:00:00Z"}, handle)
    mod_text = f"module {module_path}\n\ngo 1.21\n"
    with open(os.path.join(download_dir, f"{version}.mod"), "w", encoding="utf-8") as handle:
        handle.write(mod_text)
    zip_path = os.path.join(download_dir, f"{version}.zip")
    with zipfile.ZipFile(zip_path, "w") as archive:
        archive.writestr(f"{module_path}@{version}/go.mod", mod_text)
        archive.writestr(f"{module_path}@{version}/dep.go", 'package dep\n\nfunc Hello() string { return "ok" }\n')


def _load_lib_jail() -> Any:
    """Load lib/jail.py as a module without polluting sys.path globally."""
    jail_path = os.path.join(REPO_ROOT, "lib", "jail.py")
    lib_dir = os.path.join(REPO_ROOT, "lib")
    spec = importlib.util.spec_from_file_location("agentkit_test_lib_jail", jail_path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    import sys

    sys.path.insert(0, lib_dir)
    try:
        spec.loader.exec_module(module)
    finally:
        sys.path.remove(lib_dir)
    return module


class GoEnvHelpersTest(unittest.TestCase):
    """Unit tests for shared Go environment and credential policy helpers."""

    def test_build_go_env_jailed_exact(self) -> None:
        spec = go_env.build_go_env(
            go_env.JAIL_GO_MOD_CACHE,
            go_env.file_proxy_url(go_env.JAIL_GO_MOD_CACHE),
            go_env.GoEnvOptions(gonosumdb="private.invalid/*"),
        )
        self.assertEqual(
            spec.set_vars,
            {
                "GOMODCACHE": "/tmp/agent-kit-cache/go-mod",
                "GOPROXY": "file:///tmp/agent-kit-cache/go-mod/cache/download",
                "GONOSUMDB": "private.invalid/*",
                "GONOPROXY": "",
                "GOFLAGS": "-mod=mod",
            },
        )
        self.assertEqual(spec.unset_vars, ("GOPRIVATE",))

    def test_build_go_env_unjailed_and_codex(self) -> None:
        spec = go_env.build_go_env(
            "/host/go/pkg/mod",
            "off",
            go_env.GoEnvOptions(gocache="/repo/build/go-cache", gosumdb="off", gotoolchain="local"),
        )
        self.assertEqual(
            spec.set_vars,
            {
                "GOMODCACHE": "/host/go/pkg/mod",
                "GOPROXY": "off",
                "GONOPROXY": "",
                "GOFLAGS": "-mod=mod",
                "GOSUMDB": "off",
                "GOTOOLCHAIN": "local",
                "GOCACHE": "/repo/build/go-cache",
            },
        )
        self.assertEqual(spec.unset_vars, ("GOPRIVATE",))

    def test_merge_private_patterns_and_jail_cache_path(self) -> None:
        merged = go_env.merge_private_patterns("priv.invalid/*, other.invalid/*", "other.invalid/*,extra.invalid/*")
        self.assertEqual(merged, "priv.invalid/*,other.invalid/*,extra.invalid/*")
        self.assertEqual(
            go_env.jail_go_mod_cache({"HOME": "/tmp/home-a", "XDG_CACHE_HOME": "/tmp/xdg-a"}),
            os.path.realpath("/tmp/xdg-a/agent-kit-jail/go-mod"),
        )
        self.assertEqual(
            go_env.jail_go_mod_cache({"HOME": "/tmp/home-a"}),
            os.path.realpath("/tmp/home-a/.cache/agent-kit-jail/go-mod"),
        )

    def test_read_host_go_config_prefers_go_env(self) -> None:
        responses: dict[tuple[str, ...], go_env.CommandOutput] = {
            ("go", "env", "GOMODCACHE"): (0, "/custom/mod\n", ""),
            ("go", "env", "GOPRIVATE"): (0, "priv.invalid/*\n", ""),
            ("go", "env", "GONOSUMDB"): (0, "priv.invalid/*,extra.invalid/*\n", ""),
        }
        host = go_env.read_host_go_config(
            "go",
            {"HOME": "/home/user"},
            runner=lambda argv, env, cwd: responses[tuple(argv)],
        )
        self.assertEqual(host.modcache, "/custom/mod")
        self.assertEqual(host.private_patterns, "priv.invalid/*,extra.invalid/*")

    def test_no_hardcoded_private_host_in_agent_kit(self) -> None:
        with open(os.path.join(REPO_ROOT, "bin", "agent-kit"), encoding="utf-8") as handle:
            script = handle.read()
        self.assertNotIn("company-a", script)
        self.assertNotIn("GOPRIVATE=", script)

    def test_credential_policy_and_lib_jail_sync(self) -> None:
        jail = _load_lib_jail()
        self.assertEqual(tuple(jail.CREDENTIAL_ENV_PATTERNS), go_env.CREDENTIAL_ENV_PATTERNS)
        self.assertEqual(tuple(jail.JAIL_ENV_ALLOWLIST), go_env.JAIL_ENV_ALLOWLIST)
        for name in go_env.JAIL_ENV_ALLOWLIST:
            self.assertFalse(go_env.is_credential_env(name), name)
        for secret_name in (
            "SSH_AUTH_SOCK",
            "GIT_ASKPASS",
            "SSH_ASKPASS",
            "GITHUB_TOKEN",
            "GITLAB_TOKEN",
            "GH_TOKEN",
            "FOO_SECRET",
            "DB_PASSWORD",
            "API_KEY",
            "GH_HOST",
            "GITLAB_HOST",
        ):
            self.assertTrue(go_env.is_credential_env(secret_name), secret_name)
            self.assertTrue(jail.is_credential_env(secret_name), secret_name)
        exclude = go_env.codex_shell_env_exclude()
        self.assertEqual(exclude[0], "-c")
        self.assertTrue(exclude[1].startswith("shell_environment_policy.exclude=["))
        for pattern in go_env.CREDENTIAL_ENV_PATTERNS:
            self.assertIn(f'"{pattern}"', exclude[1])


class WarmGoOfflineTest(unittest.TestCase):
    """Offline tests for host Go cache warming and jailed offline go build."""

    def test_warm_and_offline_build_and_missing_dependency(self) -> None:
        go_binary = _find_real_go()
        if go_binary is None:
            self.skipTest("host go binary unavailable")
        with tempfile.TemporaryDirectory() as base_dir:
            host_cache = os.path.join(base_dir, "host-modcache")
            xdg_cache = os.path.join(base_dir, "xdg-cache")
            app_dir = os.path.join(base_dir, "app")
            os.makedirs(app_dir, exist_ok=True)
            _write_fake_private_module(host_cache, "private.invalid/org/dep", "v1.0.0")
            with open(os.path.join(app_dir, "go.mod"), "w", encoding="utf-8") as handle:
                handle.write("module example.invalid/app\n\ngo 1.21\n\nrequire private.invalid/org/dep v1.0.0\n")
            with open(os.path.join(app_dir, "main.go"), "w", encoding="utf-8") as handle:
                handle.write('package main\n\nimport "private.invalid/org/dep"\n\nfunc main() { _ = dep.Hello() }\n')

            base_env = {
                "HOME": os.path.join(base_dir, "home"),
                "PATH": os.path.dirname(go_binary) + os.pathsep + "/usr/bin:/bin",
                "XDG_CACHE_HOME": xdg_cache,
                "GOMODCACHE": host_cache,
                "GOCACHE": os.path.join(base_dir, "host-gocache"),
                "GOPRIVATE": "private.invalid/*",
                "AGENT_KIT_GO_WARM_PUBLIC_PROXY": "off",
            }
            os.makedirs(base_env["HOME"], exist_ok=True)

            code, diagnostic = go_env.warm_go(app_dir, go_binary, env=base_env)
            self.assertEqual((code, diagnostic), (0, ""))

            jail_cache = go_env.jail_go_mod_cache(base_env)
            verify_env = dict(base_env)
            jailed_spec = go_env.build_go_env(
                jail_cache,
                go_env.file_proxy_url(jail_cache),
                go_env.GoEnvOptions(gonosumdb="private.invalid/*"),
            )
            for key in jailed_spec.unset_vars:
                verify_env.pop(key, None)
            verify_env.update(jailed_spec.set_vars)
            verify_env["GOSUMDB"] = "off"
            verify_env["GOCACHE"] = os.path.join(base_dir, "jail-gocache")

            downloaded = subprocess.run(
                [go_binary, "mod", "download", "-json"],
                cwd=app_dir,
                env=verify_env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(downloaded.returncode, 0, downloaded.stderr)
            record = json.loads(downloaded.stdout)
            for field in ("Zip", "GoMod", "Info"):
                self.assertTrue(record[field].startswith(jail_cache + os.sep), (field, record[field]))
                self.assertTrue(os.path.isfile(record[field]), record[field])

            built = subprocess.run(
                [go_binary, "build", "./..."],
                cwd=app_dir,
                env=verify_env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(built.returncode, 0, built.stderr)

            missing_dir = os.path.join(base_dir, "missing-app")
            os.makedirs(missing_dir, exist_ok=True)
            with open(os.path.join(missing_dir, "go.mod"), "w", encoding="utf-8") as handle:
                handle.write(
                    "module example.invalid/missing\n\ngo 1.21\n\nrequire private.invalid/org/missing v1.2.3\n"
                )
            missing_code, missing_text = go_env.warm_go(missing_dir, go_binary, env=base_env)
            self.assertNotEqual(missing_code, 0)
            self.assertIn("private.invalid/org/missing@v1.2.3", missing_text)
            for root_dir, dir_names, file_names in os.walk(jail_cache):
                os.chmod(root_dir, 0o700)
                for name in dir_names:
                    os.chmod(os.path.join(root_dir, name), 0o700)
                for name in file_names:
                    os.chmod(os.path.join(root_dir, name), 0o600)


class ChainCoderValidationTest(unittest.TestCase):
    """Tests for agent-chain coder-line validation with --go."""

    def test_chain_accepts_agy_and_codex_go_flag(self) -> None:
        chain_bin = os.path.join(REPO_ROOT, "bin", "agent-chain")
        with tempfile.TemporaryDirectory() as base_dir:
            subprocess.run(["git", "init", "-q"], cwd=base_dir, check=True)
            env = dict(os.environ)
            env["PATH"] = os.path.join(REPO_ROOT, "bin") + os.pathsep + env.get("PATH", "")
            env["AGENT_KIT_JAIL"] = "off"
            for tool in ("agent-agy", "agent-codex"):
                with_prompt = subprocess.run(
                    [chain_bin, "T1", "--brief", os.path.join(base_dir, "missing.md"), "--", tool, "T1", "--go", "hi"],
                    cwd=base_dir,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertNotIn("coder command has no prompt", with_prompt.stderr, tool)
                without_prompt = subprocess.run(
                    [chain_bin, "T1", "--brief", os.path.join(base_dir, "missing.md"), "--", tool, "T1", "--go"],
                    cwd=base_dir,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(without_prompt.returncode, 2, tool)
                self.assertIn("coder command has no prompt", without_prompt.stderr, tool)


if __name__ == "__main__":
    unittest.main()
