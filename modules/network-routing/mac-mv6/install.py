#!/usr/bin/env python3
"""Install only this user's MV6 agent; no sudo or network-setting changes."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import shlex
import shutil
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from keeper import HOME, LABEL, atomic_json, read_json, read_policy


def require_mac_user():
    if sys.platform != "darwin" or os.getuid() == 0:
        raise RuntimeError("请在 macOS 上以原普通用户运行，勿使用 sudo。")


def uninstall():
    require_mac_user()
    policy = read_policy(HOME / 'policy.json', require_enrollment=False)
    original = read_json(HOME / 'original-ipv6.json', {})
    change = read_json(HOME / 'address-settings.json', {})
    if (policy.get('address_mode', 'auto') == 'fixed'
            or original.get('active') or change.get('status') == 'pending'
            or (change.get('status') == 'failed' and change.get('rollback_confirmed') is not True)):
        raise RuntimeError('请先在软件中关闭固定 IPv6 并恢复自动获取，再卸载本工具')
    agent = Path.home() / "Library/LaunchAgents" / (LABEL + ".plist")
    if agent.exists():
        spec = plistlib.loads(agent.read_bytes())
        if spec.get("Label") != LABEL or str(HOME / "keeper.py") not in spec.get("ProgramArguments", []):
            raise RuntimeError("Agent ownership mismatch; nothing removed")
    policy["enabled"] = False
    atomic_json(HOME / "policy.json", policy)
    target = "gui/" + str(os.getuid()) + "/" + LABEL
    subprocess.run(["/bin/launchctl", "bootout", target], capture_output=True, timeout=15)
    active = subprocess.run(["/bin/launchctl", "print", target], capture_output=True, timeout=5)
    if active.returncode == 0:
        raise RuntimeError("Agent still registered; files retained and policy paused")
    if agent.exists():
        agent.unlink()
    launcher = Path.home() / "Applications/校园IPv6维护.command"
    if launcher.exists() and ("# " + LABEL) in launcher.read_text():
        launcher.unlink()
    backup = HOME.with_name(HOME.name + ".stopped-" + time.strftime("%Y%m%d-%H%M%S"))
    HOME.rename(backup)
    print("已移除本工具的登录启动项，配置和日志保留在：" + str(backup))


def install(policy_path):
    require_mac_user()
    policy = read_policy(policy_path)
    agent = Path.home() / "Library/LaunchAgents" / (LABEL + ".plist")
    launcher = Path.home() / "Applications/校园IPv6维护.command"
    if any(p.exists() or p.is_symlink() for p in (HOME, agent, launcher)):
        raise RuntimeError("Existing installation or user file found; no overwrite performed")
    python = "/opt/homebrew/bin/python3"
    if not Path(python).is_file():
        raise RuntimeError("The enrolled local Python is unavailable")
    source = Path(__file__).resolve().parent
    HOME.mkdir(parents=True, mode=0o700)
    for name in ("keeper.py", "source_settings.py", "install.py", "README.md"):
        shutil.copyfile(source / name, HOME / name)
        (HOME / name).chmod(0o600)
    atomic_json(HOME / "policy.json", policy)
    atomic_json(HOME / "state.json", {"status": "NotChecked", "associations": 0, "restores": 0})
    agent.parent.mkdir(parents=True, exist_ok=True)
    spec = {
        "Label": LABEL,
        "ProgramArguments": [python, "-I", str(HOME / "keeper.py"), "cycle"],
        "RunAtLoad": True,
        "StartInterval": 60,
        "ProcessType": "Background",
        "LimitLoadToSessionType": "Aqua",
        "StandardErrorPath": str(HOME / "launchd-error.log"),
    }
    agent.write_bytes(plistlib.dumps(spec))
    agent.chmod(0o600)
    launcher.parent.mkdir(parents=True, exist_ok=True)
    command = " ".join(shlex.quote(v) for v in [python, "-I", str(HOME / "keeper.py"), "menu"])
    launcher.write_text("#!/bin/zsh\n# " + LABEL + "\nexec " + command + "\n")
    launcher.chmod(0o700)
    installed = {"home": str(HOME), "agent": str(agent), "launcher": str(launcher),
                 "installed_at": int(time.time()), "uses_admin_privilege": False}
    atomic_json(HOME / "installation.json", installed)
    response = subprocess.run(["/bin/launchctl", "bootstrap", "gui/" + str(os.getuid()), str(agent)],
                              capture_output=True, timeout=15)
    if response.returncode:
        installed["bootstrap_exit"] = response.returncode
        atomic_json(HOME / "installation.json", installed)
        raise RuntimeError("Agent registration failed; files retained for inspection")
    print(json.dumps(installed, ensure_ascii=False))


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("install", "uninstall"))
    parser.add_argument("--policy", type=Path)
    args = parser.parse_args()
    try:
        if args.mode == "install":
            if args.policy is None:
                parser.error("安装需要 --policy 指定私有登记配置。")
            install(args.policy)
        else:
            uninstall()
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        parser.exit(1, "本机 IPv6 维护安装或卸载未完成：" + str(exc) + "\n")
