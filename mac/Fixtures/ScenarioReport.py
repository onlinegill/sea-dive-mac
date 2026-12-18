"""Run the Mac scenarios and publish only known test names and outcomes."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET


MAC = Path(__file__).resolve().parents[1]
OUT = MAC / ".build" / "Scenarios"
XCT_NAME = re.compile(r"(?:-\[)?(?:SeaDiveTests\.)?(\w+)[. ](\w+)\]?")


def scenarios(model):
    # Each row supplies the Swift filter, the required results and the user-facing example.
    return [
        ("Active window", "What window is active?",
         "Reads the title of an offscreen test window.", ["FunctionalTests.testActiveWindow"]),
        ("Highlight a button", "Show me Count up",
         "Checks outline placement without pressing the button.", ["FunctionalTests.testPointAtButton"]),
        ("Click once", "Press Count up",
         "Rechecks the target and increments the counter just once.", ["FunctionalTests.testAutomaticPress"]),
        ("Fill a field", 'Type "Ready for review" into "Notes"',
         "Fills an empty field without submitting or overwriting it.", ["FunctionalTests.testTypeText"]),
        ("Change direction", "Press Count up → Show me Notes",
         "Cancels the pending press and rejects a moved target.", ["FunctionalTests.testChangeDirection"]),
        ("Circle the GitHub logo", "Open Safari and go to GitHub and circle the GitHub logo and take a screenshot of it",
         "Checks the mint ring in a PNG from a local WebKit fixture without opening Safari.",
         ["GitHubCommandTests.testSubmittedCommand"]),
        ("Write on screen", 'Write "Check the build" on screen',
         "Renders, recolors, replaces and clears an offscreen note.", ["FunctionalTests.testScreenNote"]),
        ("Review wallpaper", "Open up the settings and change the desktop background",
         "Checks explicit approval in the preview. Settings and the wallpaper write are simulated.",
         ["WallpaperCommandTests.testTypedSettingsAndWallpaperCommands",
          "WallpaperReviewTests.testOnlyExplicitApprovalSucceedsAndReleasesThePreview"]),
        ("Read warning order", "./mac/test-scenarios.sh --model" if model else "./mac/test-scenarios.sh",
         "Checks the model’s answers for two synthetic clips with opposite warning orders." if model else
         "Validates two synthetic clips with opposite warning orders locally. No model score.",
         ["ReplayTests.testWarningOrder"]),
    ]


def environment(parser, model):
    # In particular, never inherit a live Safari run or an earlier model configuration.
    env = {k: v for k, v in os.environ.items() if not k.startswith("SEA_DIVE_")}
    if model:
        for name in ("SEA_DIVE_REPLAY_URL", "SEA_DIVE_REPLAY_MODEL", "SEA_DIVE_REPLAY_KEY"):
            value = os.environ.get(name, "").strip()
            if value:
                env[name] = value
            elif name != "SEA_DIVE_REPLAY_KEY":
                parser.error(f"--model requires {name}")
    return env


def run_tests(path, methods, env):
    # SwiftPM writes XCTest XML in parallel mode. One worker keeps AppKit tests serial.
    pattern = "|".join(re.escape(method.replace(".", "/")) for method in methods)
    cmd = ["swift", "test", "--parallel", "--num-workers", "1", "--verbose",
           "--filter", rf"^SeaDiveTests\.({pattern})$", "--xunit-output", str(path)]
    # SwiftPM 6.1 can omit <skipped/>. Read the XCTest summary as it streams and
    # discard everything else, including any model errors and compiler output.
    skipped = set()
    with subprocess.Popen(cmd, cwd=MAC, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          encoding="utf-8", errors="replace") as proc:
        for line in proc.stdout:
            match = re.search(r"Test Case '([^']+)' skipped", line)
            if match and (name := XCT_NAME.fullmatch(match[1])):
                skipped.add(".".join(name.groups()))
    return proc.returncode, skipped


def read_results(path, methods, skipped):
    results = dict.fromkeys(methods, "missing")
    for case in ET.parse(path).iter("testcase"):
        # Accept SwiftPM's separate class and method or Darwin's -[Module.Class method].
        method = case.get("name", "")
        match = XCT_NAME.fullmatch(method) or XCT_NAME.fullmatch(case.get("classname", "") + "." + method)
        if not match:
            continue
        name = ".".join(match.groups())
        if name not in results:
            continue
        flags = {child.tag for child in case}
        flags.update(case.get(attr, "").lower() for attr in ("status", "result"))
        if flags & {"failure", "failed", "error"} or results[name] != "missing":
            results[name] = "failed"
        elif name in skipped or flags & {"skip", "skipped", "ignored", "notrun", "disabled"}:
            results[name] = "skipped"
        else:
            results[name] = "passed"
    return results


def report(rows, results, mode, error):
    entries = []
    for index, (title, command, scope, methods) in enumerate(rows, 1):
        tests = {method: results[method] for method in methods}
        status = next((s for s in ("failed", "missing", "skipped") if s in tests.values()), "passed")
        entries.append(dict(id=f"{index:02}", name=title, command=command, scope=scope,
                            status=status, tests=tests))
    passed = sum(row["status"] == "passed" for row in entries)
    ok = passed == len(rows) and not error
    summary = f"SeaDive · {passed}/{len(rows)} scenarios passed · {mode}"
    context = "Scenarios 01–05 use offscreen AppKit controls and simulated Accessibility."
    print(f"\n{summary}\n{context}\n")
    lines = [f"# {summary}", "", context, "", "| # | Scenario | Result | Try | Scope |", "|---|---|---|---|---|"]
    for row in entries:
        label = row["status"].upper()
        print(f'{row["id"]}  {label:<7}  {row["name"]}\n             {row["command"]}\n             {row["scope"]}')
        lines.append(f'| {row["id"]} | {row["name"]} | **{label}** | `{row["command"]}` | {row["scope"]} |')
    for method, status in results.items():
        if status != "passed":
            print(f"  {status.upper()}  {method}")
            lines.extend(["", f"- {status.upper()} `{method}`"])
    if error:
        print(error, file=sys.stderr)
        lines.extend(["", f"**{error}**"])
    data = dict(mode=mode, context=context, ok=ok, passed=passed, total=len(rows), error=error, scenarios=entries)
    (OUT / "Report.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    (OUT / "Report.json").write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print("\nReports saved in mac/.build/Scenarios/")
    return 0 if ok else 1


def main():
    parser = argparse.ArgumentParser(prog="test-scenarios.sh", allow_abbrev=False,
                                     description="Run Mac scenarios offline by default.")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--model", action="store_true", help="also send the two synthetic clips to the replay model")
    modes.add_argument("--report-only", type=Path, metavar="XML",
                       help="read XCTest XML only. Skips must be marked in the XML")
    args = parser.parse_args()
    OUT.mkdir(parents=True, exist_ok=True)
    for name in ("Report.md", "Report.json"):
        (OUT / name).unlink(missing_ok=True)
    env = environment(parser, args.model)
    rows = scenarios(args.model)
    methods = [method for *_, cases in rows for method in cases]
    mode = "Imported XML" if args.report_only else "Synthetic model test" if args.model else "Offline"
    results = dict.fromkeys(methods, "missing")
    error = None
    with tempfile.TemporaryDirectory() as folder:
        path = args.report_only or Path(folder) / "Results.xml"
        skipped = set()
        if not args.report_only:
            print(f"Running SeaDive scenarios · {mode}", flush=True)
            try:
                code, skipped = run_tests(path, methods, env)
                if code:
                    error = "Swift tests failed. Run swift test from mac/ for diagnostics."
            except OSError:
                error = "Could not start Swift. Check the Xcode command line tools."
        try:
            results = read_results(path, methods, skipped)
        except (OSError, ET.ParseError):
            error = error or "Missing or invalid XCTest XML."
    return report(rows, results, mode, error)


if __name__ == "__main__":
    sys.exit(main())
