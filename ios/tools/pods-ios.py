#!/usr/bin/env python3
"""Install the Pods iPhone app and keep its free-account signature fresh.

Only Xcode's own tools sign and install. Settings live outside the repo in
~/.config/podcasts/ios.env:

    TEAM=<Apple Personal Team ID>
    DEVICE=<devicectl identifier or name of the iPhone>

Commands:
    install     build, sign, install, and pair the app with the Mac backend
    refresh     check signing and re-sign with 4 days left (--force: now)
    status      show the signature expiry, the app's status file, and its last report to the Mac
    schedule    run `refresh` hourly, at login and after a missed hour on wake
    unschedule  remove that launchd job
"""
import datetime, fcntl, json, os, pathlib, plistlib, shutil, subprocess, sys, tempfile, time, uuid

REPO = pathlib.Path(__file__).resolve().parents[2]
STATE = pathlib.Path.home() / ".local/share/pods/ios"
CONFIG = pathlib.Path.home() / ".config/podcasts/ios.env"
BUNDLE = "dev.mcgiv.pods"
LABEL = "dev.mcgiv.pods-ios-refresh"
AGENT = pathlib.Path.home() / f"Library/LaunchAgents/{LABEL}.plist"
APP = STATE / "DerivedData/Build/Products/Release-iphoneos/Pods.app"
CONTAINER = "Library/Application Support/Pods"
REPORTS = pathlib.Path.home() / ".local/share/pods/data/AdRemovalData/Diagnostics/devices"
REFRESH_BELOW = 4 * 86400
WARN_BELOW = 2 * 86400
SIGN_IN = "Pods needs you to sign in on this Mac. Open Xcode > Settings > Apple Accounts. Renewal will retry automatically."
PROFILE_DIRS = [pathlib.Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles",
                pathlib.Path.home() / "Library/MobileDevice/Provisioning Profiles"]


class Failure(Exception):
    pass


class SignInRequired(Failure):
    pass


def log(message):
    line = f"{datetime.datetime.now().isoformat(timespec='seconds')} {message}"
    print(line, flush=True)
    STATE.mkdir(parents=True, exist_ok=True)
    with open(STATE / "refresh.log", "a") as handle:
        handle.write(line + "\n")


def config():
    if not CONFIG.exists():
        raise Failure(f"{CONFIG} is missing. Create it with TEAM=<team id> and DEVICE=<iPhone identifier>.")
    values = dict(line.strip().split("=", 1) for line in CONFIG.read_text().splitlines() if "=" in line and not line.startswith("#"))
    for key in ("TEAM", "DEVICE"):
        if not values.get(key):
            raise Failure(f"{CONFIG} needs {key}=...")
    return values


def run(args, timeout, quiet=False):
    result = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    if result.returncode and not quiet:
        output = result.stdout + result.stderr
        diagnostic = output.lower()
        if "xcodebuild" in args and any(reason in diagnostic for reason in (
                "no accounts:", "no account for team", "session has expired",
                "session is expired", "session expired", "please log in", "please sign in", "unable to log in with account",
                "failed to authenticate", "invalid credentials", "missing xcode-token")):
            raise SignInRequired(SIGN_IN)
        tail = "\n".join(output.strip().splitlines()[-25:])
        raise Failure(f"{' '.join(map(str, args[:4]))} failed ({result.returncode}):\n{tail}")
    return result


def read_state():
    try:
        return json.loads((STATE / "state.json").read_text())
    except (OSError, ValueError):
        return {}


def write_state(**changes):
    state = {**read_state(), **changes}
    STATE.mkdir(parents=True, exist_ok=True)
    pending = STATE / "state.next"
    pending.write_text(json.dumps(state, indent=2) + "\n")
    pending.replace(STATE / "state.json")


def xcode_account_missing():
    """Advisory only. Unknown Xcode preferences must never prevent a real signing attempt."""
    try:
        prefs = subprocess.run(["/usr/bin/defaults", "read", "com.apple.dt.Xcode",
                                "DVTDeveloperAccountManagerAppleIDLists"], capture_output=True, timeout=10, check=True)
        xml = subprocess.run(["/usr/bin/plutil", "-convert", "xml1", "-o", "-", "--", "-"],
                             input=prefs.stdout, capture_output=True, timeout=10, check=True)
        lists = plistlib.loads(xml.stdout)
        if isinstance(lists, dict) and all(isinstance(accounts, list) for accounts in lists.values()):
            return not any(lists.values())
    except (OSError, subprocess.SubprocessError, ValueError, plistlib.InvalidFileException):
        pass
    return None


def profile(path):
    data = run(["/usr/bin/security", "cms", "-D", "-i", str(path)], 30).stdout.encode()
    return plistlib.loads(data)


def expiry(app):
    stamp = profile(app / "embedded.mobileprovision")["ExpirationDate"]
    return stamp.replace(tzinfo=datetime.timezone.utc).timestamp()


def cached_profiles(team):
    """Xcode reuses a cached profile until it expires. Removing ours makes it ask Apple for a new seven-day one."""
    for directory in PROFILE_DIRS:
        for path in directory.glob("*.mobileprovision") if directory.is_dir() else []:
            try:
                identifier = profile(path).get("Entitlements", {}).get("application-identifier", "")
            except Exception:
                continue
            if identifier == team + "." + BUNDLE:
                yield path


def build(team, probe=False):
    """Request a fresh profile. A daily probe packages into scratch space, never the install product."""
    with tempfile.TemporaryDirectory(dir=STATE) as folder:
        scratch = pathlib.Path(folder)
        # Changing just CONFIGURATION_BUILD_DIR lets Xcode delete its previous
        # product as stale. Keep the probe's entire build database separate.
        derived = (scratch if probe else STATE) / "DerivedData"
        product = derived / "Build/Products/Release-iphoneos/Pods.app" if probe else APP
        install_id = str(uuid.uuid4())
        saved = []
        try:
            for path in cached_profiles(team):
                backup = scratch / f"cached-{len(saved)}"
                path.replace(backup)
                saved.append((path, backup))
            if not probe:
                shutil.rmtree(APP, ignore_errors=True)   # keep compiled objects
            run(["/usr/bin/xcrun", "xcodebuild", "-project", str(REPO / "ios/Pods.xcodeproj"), "-scheme", "Pods",
                 "-configuration", "Release", "-destination", "generic/platform=iOS",
                 "-derivedDataPath", str(derived), "-allowProvisioningUpdates",
                 f"DEVELOPMENT_TEAM={team}", "CODE_SIGN_STYLE=Automatic", f"PODS_INSTALL_ID={install_id}", "build"], 1800)
            if not (product / "embedded.mobileprovision").exists():
                raise Failure("The build produced no signed app.")
            if plistlib.loads((product / "Info.plist").read_bytes()).get("PodsInstallID") != install_id:
                raise Failure("The signed app is missing its installation identifier.")
            return expiry(product), install_id
        except Exception:
            for path, backup in saved:
                if not path.exists():
                    backup.replace(path)
            raise


def install(device):
    # Never launch the app. It can confirm the new profile the next time it reports.
    run(["/usr/bin/xcrun", "devicectl", "device", "install", "app", "--device", device, str(APP)], 600)


def app_status(device):
    """A locked or disconnected iPhone must not turn a successful installation into a failure."""
    with tempfile.TemporaryDirectory() as folder:
        target = pathlib.Path(folder) / "device-status.json"
        try:
            result = run(["/usr/bin/xcrun", "devicectl", "device", "copy", "from", "--device", device,
                          "--domain-type", "appDataContainer", "--domain-identifier", BUNDLE,
                          "--source", f"{CONTAINER}/device-status.json", "--destination", str(target)], 30, quiet=True)
            data = json.loads(target.read_text()) if result.returncode == 0 else None
            return data if isinstance(data, dict) else None
        except (OSError, ValueError, subprocess.TimeoutExpired):
            return None


def deliver_pair_code(device):
    """Hand the app a ten-minute, single-use sign-in code through its container. It is used on the next launch."""
    code = run([sys.executable, str(REPO / "mac/backend/manage.py"), "pair"], 30).stdout.strip()
    with tempfile.TemporaryDirectory() as folder:
        source = pathlib.Path(folder) / "pair-code"
        source.touch(mode=0o600)
        source.write_text(code)
        result = run(["/usr/bin/xcrun", "devicectl", "device", "copy", "to", "--device", device,
                      "--domain-type", "appDataContainer", "--domain-identifier", BUNDLE,
                      "--source", str(source), "--destination", f"{CONTAINER}/pair-code"], 120, quiet=True)
    if result.returncode:
        log("Could not place the pairing code on the phone. Open Pods once, then run `pods-ios.py install` again, "
            "or run `python3 mac/backend/manage.py pair` and type the code into the app.")
        return False
    log("Pairing code delivered. Open Pods within ten minutes to sign in.")
    return True


def notify(message):
    script = f'display notification {json.dumps(message)} with title "Pods iPhone app"'
    subprocess.run(["/usr/bin/osascript", "-e", script], capture_output=True, timeout=30, check=True)


def warn(key, message):
    now = time.time()
    if now - read_state().get(key, 0) < 86400:
        return True
    log(message)
    try:
        notify(message)
    except (OSError, subprocess.SubprocessError):
        log("Could not post the Mac notification. Will retry on the next check.")
        return False
    write_state(**{key: now})
    return True


def days(seconds):
    return f"{seconds / 86400:.1f} days"


def record_install(expires, install_id):
    now = time.time()
    write_state(expires=expires, installed_at=now, install_id=install_id, last_attempt=now, last_error=None,
                warned_at=0, account_warned_at=0, mismatch_warned_at=0,
                confirmation="pending", reported_expiry=None, probe_pending=False)


def check_account(state, team, renewing):
    missing = xcode_account_missing()
    if missing is not None and state.get("account_unknown"):
        write_state(account_unknown=False)
    if missing:
        warn("account_warned_at", SIGN_IN)
        return
    if renewing:
        return  # The renewal itself will request a fresh profile.

    # Loss of the preference can mean sign-out or a change in Xcode. Check
    # immediately, then daily while the format stays unknown.
    lost = missing is None and not state.get("account_unknown")
    last = max(state.get("installed_at", 0), state.get("last_probe_at", 0))
    if not lost and not state.get("probe_pending") and time.time() - last < 86400:
        return
    # A listed account can still have an expired session. If the network
    # is not yet ready on wake, leave the check due for the next hour.
    write_state(probe_pending=True)
    try:
        build(team, probe=True)
    except SignInRequired:
        if not warn("account_warned_at", SIGN_IN):
            return
    except (Failure, OSError, subprocess.TimeoutExpired):
        log("Xcode could not complete the provisioning check. Will retry next hour.")
        return
    else:
        write_state(account_warned_at=0)
    write_state(last_probe_at=time.time(), probe_pending=False, account_unknown=missing is None)


def command_install():
    settings = config()
    expires, install_id = build(settings["TEAM"])
    install(settings["DEVICE"])
    record_install(expires, install_id)
    log(f"Installed. Signature lasts {days(expires - time.time())}.")
    status = app_status(settings["DEVICE"])
    if not (status and status.get("paired")):
        deliver_pair_code(settings["DEVICE"])


def command_refresh(force):
    state = read_state()
    left = state.get("expires", 0) - time.time()
    try:
        settings = config()
        if state.get("installed_at"):
            left = check_confirmation(state) - time.time()
        renewing = force or left <= REFRESH_BELOW
        check_account(state, settings["TEAM"], renewing)
        if not renewing:
            return
        expires, install_id = build(settings["TEAM"])
        if expires - time.time() < REFRESH_BELOW:
            raise Failure(f"Apple returned a profile with only {days(expires - time.time())} left.")
        install(settings["DEVICE"])
    except (Failure, OSError, subprocess.TimeoutExpired) as error:
        detail = "Signing or installation timed out." if isinstance(error, subprocess.TimeoutExpired) else str(error)
        write_state(last_error=detail, last_attempt=time.time())
        log(f"Refresh failed with {days(left)} left: {detail}")
        if isinstance(error, SignInRequired):
            warn("account_warned_at", SIGN_IN)
        elif left <= WARN_BELOW:
            warn("warned_at", f"Could not re-sign Pods with {days(max(left, 0))} left. "
                 "Unlock the iPhone on this Mac's Wi-Fi or connect by USB. Check the Pods refresh log.")
        raise SystemExit(1)
    record_install(expires, install_id)
    log(f"Refreshed. Signature lasts {days(expires - time.time())}.")
    status = app_status(settings["DEVICE"])
    if status is not None and not status.get("paired"):
        deliver_pair_code(settings["DEVICE"])


def timestamp(value):
    return value if type(value) in (int, float) and 0 < value < 253402300800 else 0


def latest_report(install_id=None):
    """The newest status and log tail the iPhone sent the Mac (works without a cable).
    Reports from the Simulator are skipped."""
    reports = []
    for path in REPORTS.glob("*.json"):
        try:
            report = json.loads(path.read_text())
        except (OSError, ValueError):
            continue
        if not isinstance(report, dict) or not timestamp(report.get("received_at")):
            continue
        body = report.get("report")
        if not isinstance(body, dict) or body.get("simulator") is not False:
            continue  # the Simulator, or an app too old to say
        status = body.get("status")
        if install_id and (not isinstance(status, dict) or status.get("signingInstallID") != install_id):
            continue
        if str(body.get("app", "")).startswith("Pods-iOS/"):
            reports.append(report)
    return max(reports, key=lambda r: r.get("received_at", 0), default=None)


def confirmation(state, report):
    """Compare only a fresh report from this installation's phone. Reports never extend the renewal deadline."""
    installed = state.get("installed_at")
    if not installed or not state.get("install_id") or not report:
        return "pending"
    status = report["report"].get("status")
    if not isinstance(status, dict) or status.get("signingInstallID") != state["install_id"]:
        return "pending"
    # The signed build ID excludes old reports. The new app may already
    # have reported before devicectl returned success to the Mac.
    expires = timestamp(status.get("signingExpiresAt"))
    if not expires:
        return "pending"
    return "confirmed" if expires == state["expires"] else "mismatch"


def check_confirmation(state):
    """Check before deciding to renew. A phone can shorten but never extend the deadline."""
    report = latest_report(state.get("install_id"))
    result = confirmation(state, report)
    reported = state.get("reported_expiry")
    if result != "pending":
        reported = report["report"]["status"]["signingExpiresAt"]
        if result != state.get("confirmation") or reported != state.get("reported_expiry"):
            log(f"iPhone signature verification: {result}.")
            write_state(confirmation=result, reported_expiry=reported)
    if result == "mismatch":
        warn("mismatch_warned_at", "Pods on the iPhone reports a different expiry. Open Pods and check Settings > Signature expires.")
    return min(state["expires"], reported or state["expires"])


def command_status():
    state = read_state()
    if state.get("expires"):
        print(f"Signature expires {datetime.datetime.fromtimestamp(state['expires']):%a %d %b %H:%M} "
              f"({days(state['expires'] - time.time())} left)")
    else:
        print("Not installed by this tool yet.")
    if state.get("last_error"):
        print(f"Last refresh error: {state['last_error']}")
    print(f"Scheduled: {'yes' if AGENT.exists() else 'no'}")
    report = latest_report(state.get("install_id"))
    print(f"iPhone signature verification: {confirmation(state, report)}")
    if not report and state.get("install_id"):
        # Preserve diagnostics while awaiting the first report from the new app.
        report = latest_report()
        if report:
            print("The latest available report is from a different installation.")
    if report:
        body = report["report"]
        age = time.time() - report.get("received_at", 0)
        print(f"Last report to the Mac: {age / 60:.0f} min ago ({body.get('reason', '?')}, {body.get('app', '?')}, "
              f"client {report.get('client_id', '?')})")
        print("  " + json.dumps(body.get("status", {}), sort_keys=True))
        tail = str(body.get("log", "")).strip().splitlines()[-8:]
        if tail:
            print("  Log tail:\n    " + "\n    ".join(tail))
    else:
        print("Last report to the Mac: none yet")
    try:
        status = app_status(config()["DEVICE"])
        print("App status file: " + (json.dumps(status, indent=2) if status else "unavailable (phone unreachable or app never opened)"))
    except Failure as error:
        print(error)


def command_schedule():
    AGENT.parent.mkdir(parents=True, exist_ok=True)
    STATE.mkdir(parents=True, exist_ok=True)
    with open(AGENT, "wb") as handle:
        plistlib.dump({
            "Label": LABEL,
            "ProgramArguments": ["/usr/bin/python3", str(pathlib.Path(__file__).resolve()), "refresh"],
            # launchd coalesces missed calendar events into one run on wake.
            "StartCalendarInterval": {"Minute": 0},
            "RunAtLoad": True,
            "ProcessType": "Background",
            "StandardOutPath": str(STATE / "launchd.log"),
            "StandardErrorPath": str(STATE / "launchd.log"),
        }, handle)
    domain = f"gui/{os.getuid()}"
    subprocess.run(["/bin/launchctl", "bootout", f"{domain}/{LABEL}"], capture_output=True)
    run(["/bin/launchctl", "bootstrap", domain, str(AGENT)], 30)
    print(f"Scheduled {LABEL}: checks hourly and re-signs with four days left.")


def command_unschedule():
    subprocess.run(["/bin/launchctl", "bootout", f"gui/{os.getuid()}/{LABEL}"], capture_output=True)
    AGENT.unlink(missing_ok=True)
    print("Removed the refresh job.")


def main():
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    if command not in ("install", "refresh", "status", "schedule", "unschedule"):
        print(__doc__)
        raise SystemExit(2)
    STATE.mkdir(parents=True, exist_ok=True)
    lock = open(STATE / "lock", "w")
    if command in ("install", "refresh"):
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            raise SystemExit(0)   # another run is already working
    try:
        {"install": command_install, "refresh": lambda: command_refresh("--force" in sys.argv),
         "status": command_status, "schedule": command_schedule, "unschedule": command_unschedule}[command]()
    except Failure as error:
        log(str(error))
        raise SystemExit(1)


if __name__ == "__main__":
    main()
