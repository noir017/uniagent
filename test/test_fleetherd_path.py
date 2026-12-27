"""远程 agent 的 shell 里，`fleetherd` 必须是网关下发的那份（profile.d/90-fleetherd-remote.sh）。

镜像构建时跑（见 Dockerfile），用的是镜像里真实的 /etc/profile 和 home 骨架；也可以在容器里手跑：
    python3 -I test/test_fleetherd_path.py
"""
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

LOCAL = "/usr/local/bin/fleetherd"
SCRIPT = "/etc/profile.d/90-fleetherd-remote.sh"
LOGIN = (["bash", "-lc"], ["bash", "-lic"], ["sh", "-lc"])
NON_LOGIN = (["bash", "-c"], ["bash", "-ic"], ["sh", "-c"])


def setUpModule():
    # 工具不在镜像里，构建时 LOCAL 是悬空软链：在它指向的地方放一份「旧版」。装了真的就用真的。
    target = Path(os.path.realpath(LOCAL))
    if not target.exists():
        target.parent.mkdir(parents=True)
        target.write_text('#!/bin/sh\necho "stale local CLI"\nexit 2\n')
        target.chmod(0o755)
        unittest.addModuleCleanup(target.unlink)
    # 本地这份不能执行（比如 tmpfs 带 noexec）时 shell 会跳过它去找下一个，下面的测试就白过了。
    assert os.access(LOCAL, os.X_OK), f"{LOCAL} 不可执行"


class FleetherdPath(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="fleetherd-path-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.home = self.root / "home"
        (self.home / ".local/bin").mkdir(parents=True)
        for name in (".profile", ".bashrc"):
            shutil.copy(f"/opt/home-skel/{name}", self.home / name)
        # 目录名带空格和通配符：脚本里漏一个引号就会在这里失败。
        self.bin = self.root / "re mote[1]*" / "bin"
        self.bin.mkdir(parents=True)
        self.calls = self.root / "calls"
        self.shim = self.bin / "fleetherd"
        self.shim.write_text(f'#!/bin/sh\necho "$*" >> "{self.calls}"\necho "gateway: $*"\n')
        self.shim.chmod(0o755)
        self.remote = {
            "FLEETHERD_REMOTE_SOCK": str(self.root / "daemon.sock"),
            "FLEETHERD_REMOTE_CLI": str(self.shim),
        }

    def run_shell(self, shell, command, extra=None, path="/usr/local/bin:/usr/bin:/bin"):
        env = {"HOME": str(self.home), "PATH": path, "LANG": "C.UTF-8", **(extra or {})}
        return subprocess.run([*shell, command], env=env, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=30, start_new_session=True)

    def path_of(self, shell, extra=None):
        return self.run_shell(shell, 'printf %s "$PATH"', extra).stdout

    def test_remote_agent_gets_the_gateway_cli_in_every_shell(self):
        # fleetherd-remote 起 agent 时 PATH 的样子：下发的目录在最前。
        path = f"{self.bin}:/usr/local/bin:/usr/bin:/bin"
        for shell in LOGIN + NON_LOGIN:
            with self.subTest(shell=shell):
                self.calls.unlink(missing_ok=True)
                r = self.run_shell(shell, "fleetherd iterate jobs", self.remote, path)
                self.assertEqual((r.returncode, r.stdout), (0, "gateway: iterate jobs\n"), r.stderr)
                self.assertEqual(self.calls.read_text(), "iterate jobs\n", "只该执行一次")
                if "i" not in shell[1]:  # -i 没有终端时 bash 自己会往 stderr 抱怨
                    self.assertEqual(r.stderr, "")

    def test_nested_login_shells_do_not_grow_path(self):
        once = self.path_of(["bash", "-lc"], self.remote)
        nested = self.run_shell(["bash", "-lc"], """bash -lc 'bash -lc "printf %s \\"\\$PATH\\""'""", self.remote).stdout
        self.assertEqual(nested, once)
        self.assertEqual(once.split(":").count(str(self.bin)), 1)

    def test_sourcing_it_again_changes_nothing(self):
        for shell in (["bash", "-euc"], ["sh", "-euc"]):
            with self.subTest(shell=shell):
                r = self.run_shell(shell, f'. {SCRIPT}; . {SCRIPT}; printf %s "$PATH"', self.remote, "/usr/bin:/bin")
                self.assertEqual((r.returncode, r.stdout, r.stderr), (0, f"{self.bin}:/usr/bin:/bin", ""))

    def test_ordinary_shells_are_left_alone(self):
        for shell in LOGIN:
            with self.subTest(shell=shell):
                r = self.run_shell(shell, "command -v fleetherd")
                self.assertEqual((r.returncode, r.stdout), (0, f"{LOCAL}\n"), r.stderr)
                if "i" not in shell[1]:
                    self.assertEqual(r.stderr, "")
        for shell in (["bash", "-euc"], ["sh", "-euc"]):
            with self.subTest(shell=shell):
                r = self.run_shell(shell, f'. {SCRIPT}; printf %s "$PATH"', path="/usr/bin:/bin")
                self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "/usr/bin:/bin", ""))

    def test_missing_or_stale_remote_variables_change_nothing(self):
        plain_file = self.bin / "not-executable" / "fleetherd"
        plain_file.parent.mkdir()
        plain_file.write_text("")
        other = self.bin / "other-command"
        other.symlink_to(self.shim)
        cases = {
            "没有 socket": {"FLEETHERD_REMOTE_CLI": str(self.shim)},
            "没有 CLI": {"FLEETHERD_REMOTE_SOCK": self.remote["FLEETHERD_REMOTE_SOCK"]},
            "空值": {"FLEETHERD_REMOTE_SOCK": "", "FLEETHERD_REMOTE_CLI": ""},
            "路径已不存在": {**self.remote, "FLEETHERD_REMOTE_CLI": str(self.root / "gone/bin/fleetherd")},
            "不可执行": {**self.remote, "FLEETHERD_REMOTE_CLI": str(plain_file)},
            "是目录": {**self.remote, "FLEETHERD_REMOTE_CLI": str(self.bin)},
            "相对路径": {**self.remote, "FLEETHERD_REMOTE_CLI": "bin/fleetherd"},
            "不叫 fleetherd": {**self.remote, "FLEETHERD_REMOTE_CLI": str(other)},
        }
        for shell in LOGIN:
            plain = self.path_of(shell)
            for name, extra in cases.items():
                with self.subTest(shell=shell, case=name):
                    self.assertEqual(self.path_of(shell, extra), plain)
                    r = self.run_shell(shell, "command -v fleetherd", extra)
                    self.assertEqual(r.stdout, f"{LOCAL}\n", r.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
