"""Codex adapter provider proxy, cache-flag and post-run unit tests (shared harness from test_worker_codex)."""

import os
from typing import cast

from agentkit.adapters.workers.codex import DEFAULT_MODEL, PROXY_START, PROXY_STOP
from agentkit.ports.worker import ProcessResult
from agentkit.tests.test_worker_claude import HarnessApi
from agentkit.tests.test_worker_codex import USAGE_LINE, Case, RunSpec, root_of
from agentkit.tests.worker_fakes import Harness


class ProviderProxy(Case):
    def provider_env(self, h: HarnessApi, base: str = "https://gw/v1", model: str = "prov-model") -> None:
        h.runner.on(
            ("provider.py", "env"),
            out=(
                f"AGENT_KIT_PROVIDER_BASE_URL={base}\nAGENT_KIT_PROVIDER_MODEL={model}\n"
                "AGENT_KIT_PROVIDER_KEY=sk-secret\n"
            ),
        )

    def test_provider_args_and_secret_env_reach_only_worker(self) -> None:
        self.provider_env(self.h)
        self.h.runner.on(("provider.py", "limits"), out="\n1000\n")
        self.assertEqual(self.h.launch("codex", "ID1", "--provider", "gw", "p"), 0)
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--model") + 1], "prov-model")
        self.assertEqual(argv[argv.index("--provider") + 1], "gw")
        for expected in (
            "model_context_window=1000",
            "model_provider=gw",
            'model_providers.gw.name="gw"',
            'model_providers.gw.base_url="https://gw/v1"',
            'model_providers.gw.env_key="AGENT_KIT_PROVIDER_KEY"',
            'model_providers.gw.wire_api="responses"',
        ):
            self.assertIn(expected, argv)
        env = self.h.runner.called(("agent-run",))[0][1]
        self.assertEqual(env["AGENT_KIT_PROVIDER_KEY"], "sk-secret")
        self.assertNotIn("sk-secret", " ".join(argv))
        usage = self.h.runner.called(("usage.py", "codex"))[0][0]
        self.assertEqual(usage[usage.index("--provider") + 1], "gw")

    def test_proxy_start_cleanup_context_and_no_proxy_env(self) -> None:
        h = self.make({"AGENT_KIT_JAIL": "off", "no_proxy": "existing.lower", "NO_PROXY": "existing.upper"})
        self.provider_env(h)
        h.runner.on(("provider.py", "limits"), out="321\n1000\n")
        seen: list[list[str]] = []

        def sh_hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            seen.append(list(argv))
            if argv[2] == PROXY_START:
                with open(argv[7], "w", encoding="utf-8") as handle:
                    handle.write("4567\n")
                return ProcessResult(0, b"9999\n")
            return ProcessResult(0)

        h.runner.on(("sh",), hook=sh_hook)
        self.assertEqual(h.launch("codex", "ID1", "--provider", "gw", "p"), 0)
        start = next(call for call in seen if call[2] == PROXY_START)
        self.assertEqual(start[2], PROXY_START)
        self.assertTrue(start[4].endswith("/lib/codex_proxy.py"))
        self.assertEqual(start[5:7], ["https://gw/v1", "321"])
        cleanup = next(call for call in seen if call[2] == PROXY_STOP)
        self.assertEqual(cleanup[4], "9999")
        argv = self.launches(h)[0]
        self.assertIn('model_providers.gw.base_url="http://127.0.0.1:4567"', argv)
        env = h.runner.called(("agent-run",))[0][1]
        self.assertEqual(env["no_proxy"], "existing.lower,127.0.0.1,localhost")
        self.assertEqual(env["NO_PROXY"], "existing.upper,127.0.0.1,localhost")
        self.assertEqual(h.env["no_proxy"], "existing.lower")
        self.assertEqual(h.env["NO_PROXY"], "existing.upper")

    def test_no_output_limit_skips_proxy(self) -> None:
        self.provider_env(self.h, base="https://example.test/v1")
        self.h.runner.on(("provider.py", "limits"), out="\n\n")
        self.assertEqual(self.h.launch("codex", "ID1", "--provider", "gw", "p"), 0)
        self.assertEqual(self.h.runner.called(("sh",)), [])
        argv = self.launches()[0]
        self.assertIn('model_providers.gw.base_url="https://example.test/v1"', argv)
        self.assertNotIn("model_context_window", " ".join(argv))

    def test_proxy_or_limits_failure_exits_2_and_cleans_up(self) -> None:
        self.provider_env(self.h)
        self.h.runner.on(("provider.py", "limits"), out="321\n")
        cleaned: list[list[str]] = []

        def sh_hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if argv[2] == PROXY_START:
                return ProcessResult(1, b"1234\n")
            cleaned.append(list(argv))
            return ProcessResult(0)

        self.h.runner.on(("sh",), hook=sh_hook)
        self.assertEqual(self.h.launch("codex", "ID1", "--provider", "gw", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-codex: provider gw: proxy failed to start\n")
        self.assertEqual(self.launches(), [])
        self.assertTrue(cleaned)
        self.assertEqual(cleaned[0][4], "1234")
        h = self.make()
        self.provider_env(h)
        h.runner.on(("provider.py", "limits"), code=2)
        self.assertEqual(h.launch("codex", "ID1", "--provider", "gw", "p"), 2)
        self.assertEqual(self.launches(h), [])

    def test_provider_env_failure_exits_2(self) -> None:
        self.h.runner.on(("provider.py", "env"), code=2)
        self.assertEqual(self.h.launch("codex", "ID1", "--provider", "gw", "p"), 2)
        self.assertEqual(self.launches(), [])

    def test_proxy_cleanup_when_run_refused(self) -> None:
        self.provider_env(self.h)
        self.h.runner.on(("provider.py", "limits"), out="321\n")
        cleaned: list[list[str]] = []
        port_dirs: list[str] = []

        def sh_hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if argv[2] == PROXY_START:
                port_dirs.append(os.path.dirname(argv[7]))
                with open(argv[7], "w", encoding="utf-8") as handle:
                    handle.write("4567\n")
                return ProcessResult(0, b"4321\n")
            cleaned.append(list(argv))
            return ProcessResult(0)

        self.h.runner.on(("sh",), hook=sh_hook)
        self.h.runner.on(("agent-run",), hook=lambda argv, env: ProcessResult(75))
        self.assertEqual(self.h.launch("codex", "ID1", "--provider", "gw", "p"), 75)
        self.assertEqual(self.h.logs.files, {})
        self.assertTrue(cleaned)
        self.assertEqual(cleaned[0][4], "4321")
        self.assertTrue(port_dirs)
        self.assertFalse(os.path.exists(port_dirs[0]))

    def test_default_provider_flag_is_empty_and_not_allowed(self) -> None:
        self.assertEqual(self.h.launch("codex", "ID1", "--provider", "default", "p"), 0)
        argv = self.launches()[0]
        self.assertNotIn("--provider", argv)
        self.assertEqual(self.h.runner.called(("provider.py", "env")), [])
        allowed = self.h.runner.called(("provider.py", "allowed"))[0][0]
        self.assertEqual(allowed[3:], ["--name", "default"])
        self.h.runner.on(("provider.py", "allowed"), code=1)
        self.assertEqual(self.h.launch("codex", "ID2", "--provider", "gw", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-codex: provider gw: not allowed in this repo\n")
        self.assertEqual(self.launches(), self.launches()[:1])


class CacheFlags(Case):
    def test_go_args_and_footer(self) -> None:
        self.cache_harness(self.h)
        os.makedirs(os.path.join(self.root, "go-cache"), exist_ok=True)
        self.h.runner.on(("go",), out=os.path.join(self.root, "go-cache") + "\n")
        self.assertEqual(self.h.launch("codex", "ID1", "--go", "p"), 0)
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--flags") + 1], "go")
        joined = " ".join(argv)
        for value in (
            'GOPROXY="off"',
            'GOFLAGS="-mod=mod"',
            'GOSUMDB="off"',
            'GOTOOLCHAIN="local"',
            f'GOMODCACHE="{self.root}/go-cache"',
            f'GOCACHE="{self.root}/build/go-cache"',
            f'shell_environment_policy.set.PATH="{os.path.join(self.h.tmp, "toolbin")}:',
        ):
            self.assertIn(value, joined)
        prompt = argv[-1]
        self.assertIn("For Go, work offline:", prompt)
        self.assertIn("never try the network.", prompt)
        self.assertNotIn("full network access", prompt)
        self.assertNotIn("sandbox_workspace_write.network_access=true", joined)

    def test_shell_environment_policy_excludes_credentials(self) -> None:
        self.assertEqual(self.h.launch("codex", "ID1", "p"), 0)
        argv = self.launches()[0]
        joined = " ".join(argv)
        expected = (
            'shell_environment_policy.exclude=["*TOKEN*","*SECRET*","*PASSWORD*","*_KEY",'
            '"SSH_AUTH_SOCK","SSH_ASKPASS","GIT_ASKPASS","GH_*","GITLAB_*"]'
        )
        self.assertIn(expected, joined)

    def test_pnpm_major_version_store_and_npm_ordering(self) -> None:
        self.cache_harness(self.h)

        def pnpm_hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if "--version" in argv:
                return ProcessResult(0, b"11.24.0\n")
            return ProcessResult(0)

        self.h.runner.on(("pnpm",), hook=pnpm_hook)
        self.assertEqual(self.h.launch("codex", "ID1", "--npm", "--pnpm", "p"), 0)
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--flags") + 1], "pnpm,npm")
        joined = " ".join(argv)
        self.assertIn(f'npm_config_store_dir="{self.root}/build/pnpm-store"', joined)
        self.assertIn(f'npm_config_cache="{self.root}/build/pnpm-cache"', joined)
        self.assertIn(f'npm_config_cache="{self.root}/build/npm-cache"', joined)
        self.assertLess(joined.index("pnpm-cache"), joined.index("npm-cache"))
        self.assertIn('npm_config_verify_deps_before_run="false"', joined)
        self.assertIn("For pnpm, work offline:", argv[-1])
        self.assertIn("For npm, work offline:", argv[-1])
        h = self.make()
        self.cache_harness(h)

        def pnpm10_hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if "--version" in argv:
                return ProcessResult(0, b"10.33.2\n")
            if "store" in argv:
                return ProcessResult(0, b"/custom/store\n")
            return ProcessResult(0)

        h.runner.on(("pnpm",), hook=pnpm10_hook)
        self.assertEqual(h.launch("codex", "ID2", "--pnpm", "p"), 0)
        self.assertIn('npm_config_store_dir="/custom/store"', " ".join(self.launches(h)[0]))

    def test_flutter_args(self) -> None:
        self.cache_harness(self.h)
        self.assertEqual(self.h.launch("codex", "ID1", "--flutter", "p"), 0)
        argv = self.launches()[0]
        joined = " ".join(argv)
        self.assertIn(f'PATH="{self.root}/build/flutter-sdk/3.27.0/bin:', joined)
        self.assertIn(f'PUB_CACHE="{self.root}/build/pub-cache"', joined)
        self.assertIn('FLUTTER_SUPPRESS_ANALYTICS="true"', joined)
        self.assertIn(f'XDG_CONFIG_HOME="{self.root}/build/flutter-home"', joined)

    def test_gradle_args_and_refusals(self) -> None:
        wrapper = os.path.join(self.root, "gradle", "wrapper")
        os.makedirs(wrapper, exist_ok=True)
        with open(os.path.join(wrapper, "gradle-wrapper.properties"), "w", encoding="utf-8") as handle:
            handle.write("distributionUrl=https\\://services.gradle.org/distributions/gradle-9.0-bin.zip\n")
        source = os.path.join(self.h.home, ".gradle", "wrapper", "dists", "gradle-9.0-bin", "hash")
        os.makedirs(source, exist_ok=True)
        with open(os.path.join(source, "dist.txt"), "w", encoding="utf-8") as handle:
            handle.write("cached distribution\n")
        self.assertEqual(self.h.launch("codex", "ID1", "--gradle", "p"), 0)
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--flags") + 1], "gradle")
        joined = " ".join(argv)
        self.assertIn(f'GRADLE_USER_HOME="{self.root}/build/gradle-home"', joined)
        self.assertIn(f'GRADLE_RO_DEP_CACHE="{self.h.home}/.gradle/caches"', joined)
        self.assertIn("This is a no-network Gradle session:", argv[-1])
        self.assertTrue(
            os.path.isfile(
                os.path.join(
                    self.root, "build", "gradle-home", "wrapper", "dists", "gradle-9.0-bin", "hash", "dist.txt"
                )
            )
        )
        self.assertEqual(self.h.launch("codex", "ID2", "--gradle", "--sandbox", "read-only", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-codex: --gradle requires --sandbox workspace-write\n")
        h = self.make()
        os.symlink(os.path.join(h.tmp, "elsewhere"), os.path.join(root_of(h), "build", "gradle-home"))
        self.assertEqual(h.launch("codex", "ID1", "--gradle", "p"), 2)
        self.assertEqual(
            h.err.getvalue(), "agent-codex: refusing build/gradle-home: symlink or non-directory component\n"
        )

    def test_resume_carries_cache_flags(self) -> None:
        self.cache_harness(self.h)
        os.makedirs(os.path.join(self.root, "go-cache"), exist_ok=True)
        self.h.runner.on(("go",), out=os.path.join(self.root, "go-cache") + "\n")
        self.h.store.records["ID1"] = {"cwd": self.root, "flags": "go"}
        self.assertEqual(self.h.launch("codex", "ID1", "--resume", "s1", "p"), 0)
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--flags") + 1], "go")
        self.assertIn("--append", argv[: argv.index("--")])
        self.assertIn(f'GOMODCACHE="{self.root}/go-cache"', " ".join(argv))
        self.assertEqual(self.probes(), [])

    def test_cache_refusals(self) -> None:
        self.cache_harness(self.h)
        self.assertEqual(self.h.launch("codex", "ID1", "--go", "--sandbox", "read-only", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-codex: cache flags require --sandbox workspace-write\n")
        h = self.make()
        self.cache_harness(h)
        h.env["PATH"] = os.path.join(h.tmp, "empty-bin")
        self.assertEqual(h.launch("codex", "ID1", "--go", "p"), 2)
        self.assertIn("agent-codex: go not found (PATH or mise in", h.err.getvalue())
        h2 = self.make()
        os.symlink(os.path.join(h2.tmp, "elsewhere"), os.path.join(root_of(h2), "build", "go-cache"))
        self.cache_harness(h2)
        self.assertEqual(h2.launch("codex", "ID1", "--go", "p"), 2)
        self.assertEqual(h2.err.getvalue(), "agent-codex: refusing symlinked build/go-cache\n")


class PostRun(Case):
    def test_usage_and_ledger(self) -> None:
        self.assertEqual(self.h.launch("codex", "ID1", "p"), 0)
        self.assertEqual(self.h.logs.text("ID1.out"), "answer\n" + USAGE_LINE + "\n")
        usage = self.h.runner.called(("usage.py", "codex"))[0]
        self.assertEqual(
            usage[0][2:],
            [
                "codex",
                "--log",
                "-",
                "--model",
                DEFAULT_MODEL,
                "--registry",
                "/runs/ID1.run.json",
            ],
        )
        self.assertEqual(usage[2], b"log\n")
        ledger = self.h.runner.called(("ledger.py", "append"))[0][0]
        self.assertEqual(
            ledger[3:],
            [
                os.path.join(self.root, "build", "logs"),
                "ID1",
                USAGE_LINE,
                "/runs/ID1.run.json",
            ],
        )

    def test_result_normalization_and_failover_append(self) -> None:
        self.install_run(self.h, RunSpec(result_text="final answer"))
        self.assertEqual(self.h.launch("codex", "ID1", "p"), 0)
        self.assertEqual(self.h.logs.text("ID1.out"), "final answer\n" + USAGE_LINE + "\n")
        h = self.make({"AGENT_KIT_JAIL": "off", "AGENT_KIT_FAILOVER_APPEND": "1"})
        h.logs.files["ID1.out"] = b"earlier\n"
        self.install_run(h, RunSpec(result_text="next"))
        self.assertEqual(h.launch("codex", "ID1", "p"), 0)
        self.assertEqual(h.logs.text("ID1.out"), "earlier\nnext\n" + USAGE_LINE + "\n")

    def test_killed_marker_and_status_pass_through(self) -> None:
        self.h.logs.files["ID1.killed"] = b"wall-clock cap reached\nmore\n"
        self.install_run(self.h, RunSpec(code=124, result_text="partial"))
        self.assertEqual(self.h.launch("codex", "ID1", "p"), 124)
        out = self.h.logs.text("ID1.out")
        self.assertIn("partial\nKILLED: wall-clock cap reached\n" + USAGE_LINE + "\n", out)
        self.assertNotIn("KILLED: more", out)
        h = self.make()
        self.install_run(h, RunSpec(code=7, result_text="failed"))
        self.assertEqual(h.launch("codex", "ID1", "p"), 7)
        self.assertNotIn("KILLED:", h.logs.text("ID1.out"))

    def test_status_75_writes_nothing_and_publish_failure_exits_3(self) -> None:
        self.h.runner.on(("agent-run",), hook=lambda argv, env: ProcessResult(75))
        self.assertEqual(self.h.launch("codex", "ID1", "p"), 75)
        self.assertEqual(self.h.logs.files, {})
        self.assertEqual(self.h.runner.called(("usage.py", "codex")), [])
        h = self.make()
        h.logs.fail.add("ID1.out")
        self.assertEqual(h.launch("codex", "ID1", "p"), 3)
        self.assertEqual(h.err.getvalue(), "agent-codex: refusing to publish ID1.out\n")
        self.assertEqual(h.runner.called(("usage.py", "codex")), [])

    def test_missing_log_or_usage_helper(self) -> None:
        self.install_run(self.h, RunSpec(log_text=None, result_text="answer"))
        self.assertEqual(self.h.launch("codex", "ID1", "p"), 0)
        self.assertEqual(self.h.logs.text("ID1.out"), "answer\nusage: unavailable (no log)\n")
        h = cast(
            HarnessApi, Harness(lib_files=("safefile.py", "provider.py", "models.py"), env={"AGENT_KIT_JAIL": "off"})
        )
        self.addCleanup(h.cleanup)
        root = root_of(h)
        os.makedirs(os.path.join(root, "build", "logs"), exist_ok=True)
        h.runner.on(("agent-kit", "root"), hook=lambda a, e: ProcessResult(0, (root + "\nrepo\n").encode()))
        h.runner.on(("agent-kit", "config", "agents.allowed"), out="codex\n")
        self.install_run(h)
        self.assertEqual(h.launch("codex", "ID1", "p"), 0)
        self.assertEqual(h.logs.text("ID1.out"), "answer\n")
