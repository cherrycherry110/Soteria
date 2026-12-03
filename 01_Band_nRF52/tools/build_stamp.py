"""PlatformIO post-script: stamp the firmware with the git commit it is built from.

Wired in platformio.ini as `extra_scripts = post:tools/build_stamp.py`, so every
environment inherits it. It defines BAND_BUILD_ID for the project sources only
(`projenv`), which main.cpp prints in serial `?` (`build=`) and writes into each
/battlog boot marker (`B,<boot_id>,<build>,<period_min>`). It also defines
BAND_BUILD_ENV (the PlatformIO env), printed in `?` as `env=`. A capture then
names the firmware that produced it instead of relying on the flash log.

Value: the short HEAD SHA (`git rev-parse --short=7 HEAD`), plus `-dirty` when a
firmware input differs from that commit. "Firmware input" is deliberately
narrower than the repository: docs and bench captures under FieldLogs/ change
during every run and must not make a clean firmware build read as dirty.
`unknown` when git is unavailable (for example a source zip).

The define reaches project sources only, so a new SHA recompiles src/, not the
framework.
"""

import subprocess

Import("env")  # noqa: F821 -- injected by PlatformIO/SCons

try:
    Import("projenv")  # noqa: F821
except Exception:  # pylint: disable=broad-except
    projenv = env  # noqa: F821 -- e.g. IDE integration dumps

# Relative to $PROJECT_DIR (01_Band_nRF52/). Everything that changes the binary.
FIRMWARE_INPUTS = ("src", "include", "lib", "platformio.ini", "tools/build_stamp.py")


def _git(*args):
    return subprocess.run(
        ("git",) + args,
        cwd=env.subst("$PROJECT_DIR"),  # noqa: F821
        capture_output=True,
        text=True,
        timeout=10,
    )


def build_id():
    try:
        head = _git("rev-parse", "--short=7", "HEAD")
        sha = head.stdout.strip()
        if head.returncode != 0 or not sha:
            return "unknown"
        status = _git("status", "--porcelain", "--untracked-files=all", "--",
                      *FIRMWARE_INPUTS)
        if status.returncode != 0 or status.stdout.strip():
            return sha + "-dirty"
        return sha
    except (OSError, subprocess.SubprocessError):
        return "unknown"


BUILD_ID = build_id()
# The PlatformIO env names the actuator/pin map and options such as the 20 s
# wake sniff, which the SHA alone cannot: two envs build the same commit.
BUILD_ENV = env.subst("$PIOENV") or "unknown"  # noqa: F821
projenv.Append(CPPDEFINES=[
    ("BAND_BUILD_ID", projenv.StringifyMacro(BUILD_ID)),
    ("BAND_BUILD_ENV", projenv.StringifyMacro(BUILD_ENV)),
])
print("[build_stamp] BAND_BUILD_ID=%s BAND_BUILD_ENV=%s" % (BUILD_ID, BUILD_ENV))
