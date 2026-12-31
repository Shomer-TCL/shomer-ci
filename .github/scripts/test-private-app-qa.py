#!/usr/bin/env python3
"""Policy/shape checks only. No private checkout, secret, network or Android."""
import pathlib
import re
import subprocess
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOW = (ROOT / ".github/workflows/private-app-qa.yml").read_text()
SCRIPT = (ROOT / ".github/scripts/private-app-qa.sh").read_text()
NOTES = (ROOT / ".github/workflows/notes-private-qa.yml").read_text()
PRINT = (ROOT / ".github/workflows/print-private-qa.yml").read_text()
VIDEO = (ROOT / ".github/workflows/video-private-qa.yml").read_text()
EXPECTED = {
    "books": "9c26d2dd17208df20b6b1e405b88ae65f7f59d66",
    "list": "493da67d16c1222a6a1b6be40857020328f6558d",
    "notes": "0357e61113d41290ef28a5e20fd34ca22517de0b",
    "print": "a27a2266436baffaadb35e51c2e5258a515ab280",
    "video": "4b1b2101531701ff2c49e0a1ca8a887a9c275644",
    "weather": "5ed04746f7022ea9ec1788f56d12c8851ae9eb97",
}


class PrivatePolicyTest(unittest.TestCase):
    def test_manual_main_and_fixed_matrix(self):
        self.assertIn("on:\n  workflow_dispatch:\n", WORKFLOW)
        for event in ("pull_request", "pull_request_target", "push", "workflow_call", "schedule"):
            self.assertNotRegex(WORKFLOW, rf"(?m)^  {event}:")
        self.assertIn("environment: private-app-ci", WORKFLOW)
        self.assertIn("github.ref == 'refs/heads/main'", WORKFLOW)
        self.assertEqual(dict(re.findall(r"- app: (\w+)\s+read_key: (\w+)", WORKFLOW)),
                         {name: name.upper() + "_READ_KEY" for name in EXPECTED})
        self.assertEqual(dict(re.findall(r"^\s+(\w+)\)\s+wanted=([0-9a-f]{40}) ;;", SCRIPT, re.M)), EXPECTED)
        self.assertIn("refs/heads/$branch", SCRIPT)
        self.assertIn('rev-parse FETCH_HEAD)" == "$wanted"', SCRIPT)

    def test_no_private_cache_artifact_or_raw_log(self):
        self.assertNotIn("upload-artifact", WORKFLOW)
        self.assertNotIn("download-artifact", WORKFLOW)
        self.assertNotIn("contents: write", WORKFLOW)
        self.assertNotIn("pull-requests:", WORKFLOW)
        self.assertNotIn("id-token:", WORKFLOW)
        checkout = WORKFLOW.index("DEPLOY_KEY:")
        for occurrence in re.finditer(r"actions/cache/save@", WORKFLOW):
            self.assertLess(occurrence.start(), checkout)
        self.assertNotIn("~/.gradle", WORKFLOW)
        self.assertNotIn("~/.m2", WORKFLOW)
        self.assertEqual(WORKFLOW.count("DEPLOY_KEY:"), 1)
        self.assertIn("env -i", SCRIPT)
        self.assertIn('> "$sshdir/key"', SCRIPT)
        self.assertIn("unset DEPLOY_KEY", SCRIPT)
        self.assertIn("StrictHostKeyChecking=yes", SCRIPT)
        self.assertIn("HostKeyAlgorithms=ssh-ed25519", SCRIPT)
        self.assertIn("GIT_LFS_SKIP_SMUDGE=1", SCRIPT)
        self.assertIn('>"$logs/$step.log" 2>&1', SCRIPT)
        self.assertIn("rm -rf -- \"$private\"", SCRIPT)

    def test_notes_single_app_is_fixed_and_local_only(self):
        self.assertIn("on:\n  workflow_dispatch:\n", NOTES)
        self.assertIn("github.ref == 'refs/heads/main'", NOTES)
        self.assertIn("environment: private-app-ci", NOTES)
        self.assertEqual(dict(re.findall(r"- app: (\w+)\s+read_key: (\w+)", NOTES)), {"notes": "NOTES_READ_KEY"})
        for bad in ("upload-artifact", "download-artifact", "contents: write", "id-token:", "pull_request:", "workflow_call:"):
            self.assertNotIn(bad, NOTES)
        self.assertIn('if [[ "$app" == notes ]]; then branch=shulem-notes-viewer-editor-dec30; fi', SCRIPT)
        checkout = NOTES.index("DEPLOY_KEY:")
        for occurrence in re.finditer(r"actions/cache/save@", NOTES):
            self.assertLess(occurrence.start(), checkout)
        self.assertIn("private-app-qa.sh cleanup", NOTES)

    def test_print_single_app_matches_notes_security_boundary(self):
        self.assertEqual(PRINT, NOTES.replace("Notes", "Print").replace("notes", "print").replace("NOTES_READ_KEY", "PRINT_READ_KEY"))
        self.assertIn("if [[ \"$app\" == print ]]; then branch=shulem-print-redesign; fi", SCRIPT)
        self.assertIn("^([1-9]|10|11|2[0-9]|30)$", SCRIPT)

    def test_video_single_app_release_proof(self):
        expected = NOTES.replace("Notes","Video").replace("notes","video").replace("NOTES_READ_KEY","VIDEO_READ_KEY")
        expected = re.sub(r"(?ms)^      - name: Restore pinned public Android SDK/image\n.*?(?=^      - name: Install public toolchain\n)", "", expected)
        expected = re.sub(r"(?ms)^      - name: Save public SDK/image\n.*?(?=^      - name: Retrieve fixed exact private source\n)", "", expected)
        diagnostic = re.search(r"(?ms)^      - name: Report bounded Video build failure categories\n.*?(?=^      - name: Run complete Android 11 synthetic native checks locally\n)", VIDEO)
        self.assertIsNotNone(diagnostic)
        self.assertEqual(VIDEO.replace(diagnostic.group(0), ""), expected)
        self.assertNotIn("sdk-cache", VIDEO)
        self.assertIn("if: failure()", diagnostic.group(0))
        self.assertIn("grep -Eiq", diagnostic.group(0))
        self.assertNotRegex(diagnostic.group(0), r"\b(cat|tail|head|sed|tee)\b")
        self.assertNotRegex(diagnostic.group(0), r"echo[^\n]*\$")
        self.assertIn('if [[ "$app" == video ]]; then branch=shulem/video-player-0.1.2; fi', SCRIPT)
        self.assertIn("Exact release-tested unsigned payload SHA256", SCRIPT)
        self.assertIn("Exact release-tested manifest SHA256", SCRIPT)
        self.assertIn("assert actual==open(sys.argv[2]).read().strip()", SCRIPT)
        self.assertIn('sha256sum -c "$private/video-before.sha256"', SCRIPT)
        self.assertIn("^[0-9a-f]{64}$", SCRIPT)
        self.assertNotIn("upload-artifact", VIDEO)
        self.assertIn("^(4[0-9]|5[0-9]|6[0-4])$", SCRIPT)
        self.assertIn("Video fixture success marker: yes", SCRIPT)
        self.assertIn("Video instrumentation success result: yes", SCRIPT)
        self.assertIn("Video instrumentation bootstrap or process crash: yes", SCRIPT)

    def test_actual_host_native_coverage_and_shell_syntax(self):
        self.assertIn('tasks=(":$app:core:selfTest" ":$app:app:assembleDebug")', SCRIPT)
        self.assertIn('tasks=(":video:core:selfTest" ":video:app:assembleDebugAndroidTest" ":video:app:assembleRelease")', SCRIPT)
        self.assertIn("bash .github/scripts/video-e2e.sh", SCRIPT)
        self.assertIn("python3 .github/scripts/weather-e2e.py", SCRIPT)
        self.assertIn("python3 .github/tests/smoke.py --group", SCRIPT)
        self.assertIn("for group in intake opens-first opens-second replacement", SCRIPT)
        self.assertIn("android.permission.INTERNET", SCRIPT)
        subprocess.run(["bash", "-n", str(ROOT / ".github/scripts/private-app-qa.sh")], check=True)


if __name__ == "__main__":
    unittest.main()
