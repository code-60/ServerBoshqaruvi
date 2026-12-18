"""Tests of validated resource targets. No live accounts, system commands or Docker services."""
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("sb_limits", Path(__file__).resolve().parents[1] / "ServerBoshqaruvi/Operations/limits.py")
limits = importlib.util.module_from_spec(spec)
spec.loader.exec_module(limits)


class ResourceLimits(unittest.TestCase):
    def test_invalid_form_and_stale_target(self):
        with patch.object(limits, "users", return_value={}), patch.object(limits, "isolate") as isolate:
            for args in ({"target": "root"}, {"target": "alice · UID 1050"}, {"name": "../root"}, {}):
                with self.assertRaises(ValueError):
                    limits.perform("limitHome", args)
            isolate.assert_not_called()

    def test_numeric_limits(self):
        for value in ["1%", "-1", "01", "1000", "１２", "infinity", "0", "1\n"]:
            with self.assertRaises(ValueError):
                limits.amount(value, 1, 100)

    def test_quota_preserves_inode_limits(self):
        usage = "/dev/vdb 512 1024 2048 0 100 320 640 0"
        def command(args, *ignored):
            if args[0] == "setquota":
                self.assertEqual(args, ["setquota", "-u", "1088", "4096", "8192", "320", "640", "/home"])
                return ""
            return "Disk quotas\nFilesystem\n" + usage

        with patch.object(limits, "call", side_effect=command), patch.object(limits, "quotas_enabled", return_value=True):
            self.assertEqual(limits.quota_usage(1088), (512, 1024, 2048, 320, 640))
            usage = "/dev/vdb 512 4096 8192 0 100 320 640 0"
            user = SimpleNamespace(pw_uid=1088, pw_name="tenant")
            limits.set_quota(user, dict(soft="4", hard="8"))
            with self.assertRaises(ValueError):
                limits.set_quota(user, dict(soft="10", hard="8"))
            usage = "unknown quota output"
            with self.assertRaises(ValueError):
                limits.set_quota(user, dict(soft="4", hard="8"))

    def test_quota_unavailable_no_write(self):
        with patch.object(limits, "quotas_enabled", return_value=False), patch.object(limits, "call") as command:
            with self.assertRaises(ValueError):
                limits.set_quota(None, {"soft": "20", "hard": "100"})
            command.assert_not_called()

    def test_systemd_slice_and_headroom(self):
        with tempfile.TemporaryDirectory() as work:
            target = Path(work) / "user-1099.slice"
            target.mkdir()
            (target / "memory.current").write_text(str(110 * limits.MIB))
            (target / "pids.current").write_text("12")
            (target / "pids.max").write_text("60")
            (target / "cpu.max").write_text("50000 100000")
            (target / "memory.max").write_text(str(256 * limits.MIB))
            user = SimpleNamespace(pw_uid=1099, pw_name="tenant")
            with patch.object(limits, "active_slice", return_value=True), patch.object(limits, "group", return_value=target), \
                    patch.object(limits, "call") as command:
                with self.assertRaises(ValueError):
                    limits.set_slice(user, dict(cpu="50", memory="128", tasks="60"))
                command.assert_not_called()
                limits.set_slice(user, dict(cpu="50", memory="256", tasks="60"))
                command.assert_called_once_with(["systemctl", "set-property", "user-1099.slice", "CPUQuota=50%",
                                                 "MemoryMax=268435456", "TasksMax=60"])
                with self.assertRaises(ValueError):
                    limits.set_slice(user, dict(cpu="60", memory="256", tasks="60"))

    def test_exclude_privileged_or_mounted_docker(self):
        cid = "a" * 64
        fields = [cid, "/fixture", "1055:1055", True, False, [], "", "none", "private", [], 0, 0, 0, 0, 0]
        for index, value, mounts, accept in [(2, "1055", 0, True), (2, "0", 0, False),
                                               (4, True, 0, False), (7, "host", 0, False),
                                               (2, "1055", 1, False), (5, ["SYS_ADMIN"], 0, False)]:
            record = fields.copy()
            record[index] = value
            row = "\t".join(json.dumps(x) for x in record + [mounts])
            with patch.object(limits.shutil, "which", return_value="docker"), \
                    patch.object(limits.Path, "is_socket", return_value=True), \
                    patch.object(limits, "call", side_effect=[cid, row]):
                self.assertEqual(bool(limits.docker_targets()), accept)

    def test_docker_swap_and_reread(self):
        cid = "b" * 64
        record = {"Id": cid, "Name": "/tenant"}
        reply = ["32MiB / 512MiB", "", "250000000 268435456 536870912"]
        with patch.object(limits, "call", side_effect=reply) as command:
            limits.update_container(record, dict(cpu="25", memory="256", total="512"))
            self.assertEqual(command.call_args_list[1].args[0],
                             limits.DOCKER + ["update", "--cpus", "0.25", "--memory", "256m", "--memory-swap", "512m", cid])
        with patch.object(limits, "call", return_value="32MiB / 512MiB") as command:
            with self.assertRaises(ValueError):
                limits.update_container(record, dict(cpu="25", memory="512", total="256"))
            self.assertEqual(command.call_count, 1)


if __name__ == "__main__":
    unittest.main()
