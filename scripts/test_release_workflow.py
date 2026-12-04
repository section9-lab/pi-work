import re
import unittest
from pathlib import Path


REPOSITORY_ROOT = Path(__file__).resolve().parents[1]
WORKFLOW_PATH = REPOSITORY_ROOT / ".github/workflows/release-macos.yml"
PROJECT_PATH = REPOSITORY_ROOT / "project.yml"
INFO_PLIST_PATH = REPOSITORY_ROOT / "PiWork/Resources/Info.plist"
AGENT_HOST_LOCK_PATH = REPOSITORY_ROOT / "AgentHost/bun.lock"
AGENT_HOST_PACKAGE_PATH = REPOSITORY_ROOT / "AgentHost/package.json"


class ReleaseWorkflowTests(unittest.TestCase):
    def workflow_text(self):
        self.assertTrue(
            WORKFLOW_PATH.is_file(),
            "The tag-triggered macOS release workflow must exist.",
        )
        return WORKFLOW_PATH.read_text()

    def job_text(self, name):
        workflow = self.workflow_text()
        marker = f"\n  {name}:\n"
        start = workflow.index(marker) + len(marker)
        next_job = re.search(r"(?m)^  [A-Za-z0-9_-]+:$", workflow[start:])
        return workflow[start:] if next_job is None else workflow[start:start + next_job.start()]

    def test_version_tag_triggers_release(self):
        workflow = self.workflow_text()

        self.assertIn("tags:", workflow)
        self.assertIn('"v*"', workflow)
        self.assertIn("GITHUB_REF_NAME", workflow)
        self.assertIn("PROJECT_VERSION", workflow)

    def test_app_updates_require_signed_archives_and_feeds(self):
        workflow = self.workflow_text()
        self.assertIn("secrets.SPARKLE_ED25519_PRIVATE_KEY", workflow)
        self.assertIn("scripts/generate-appcast.py", workflow)
        self.assertIn("dist/appcast-*.xml", workflow)
        self.assertIn("SURequireSignedFeed: true", PROJECT_PATH.read_text())
        self.assertIn("SUVerifyUpdateBeforeExtraction: true", PROJECT_PATH.read_text())
        self.assertIn('CFBundleVersion: "$(MARKETING_VERSION)"', PROJECT_PATH.read_text())

    def test_installed_app_reports_the_marketing_version(self):
        project = PROJECT_PATH.read_text()
        info_plist = INFO_PLIST_PATH.read_text()

        self.assertIn(
            'CFBundleShortVersionString: "$(MARKETING_VERSION)"',
            project,
        )
        self.assertIn("<string>$(MARKETING_VERSION)</string>", info_plist)

    def test_release_builds_native_arm64_packages_only(self):
        workflow = self.workflow_text()

        self.assertIn("macos-15", workflow)
        self.assertIn("arch: arm64", workflow)
        # Intel support was dropped in 0.1.65: the x86 test and package jobs
        # were the slowest part of every release and are no longer built.
        self.assertNotIn("macos-15-intel", workflow)
        self.assertNotIn("x86_64", workflow)

    def test_validation_tests_and_archives_are_independent_release_gates(self):
        validation = self.job_text("validate")
        tests = self.job_text("test")
        packages = self.job_text("package")
        release = self.job_text("release")

        self.assertIn("Run application tests", tests)
        self.assertNotIn("Build archive", tests)
        self.assertIn("Build archive", packages)
        self.assertNotIn("Run application tests", packages)
        self.assertIn("strategy:", tests)
        self.assertIn("strategy:", packages)
        self.assertNotIn("x86_64", tests)
        self.assertNotIn("x86_64", packages)
        self.assertNotIn("needs:", tests)
        self.assertNotIn("needs:", packages)
        self.assertIn("Type-check Agent Host", validation)
        self.assertIn("runs-on: macos-15", validation)
        self.assertNotIn("strategy:", validation)
        self.assertIn("needs: [validate, test, package]", release)

    def test_release_uses_ad_hoc_signing_without_notarization(self):
        workflow = self.workflow_text()

        self.assertIn("CODE_SIGNING_ALLOWED=NO", workflow)
        self.assertIn(
            'codesign --force --deep --preserve-metadata=entitlements,flags,runtime --sign - "$app_path"',
            workflow,
        )
        self.assertIn('codesign --force --sign - "$dmg_path"', workflow)
        self.assertNotIn("notarytool", workflow)
        self.assertNotIn("stapler", workflow)

    def test_release_requires_no_apple_credentials(self):
        workflow = self.workflow_text()

        for secret_name in (
            "MACOS_CERTIFICATE_P12",
            "MACOS_CERTIFICATE_PASSWORD",
            "APPLE_ID",
            "APPLE_APP_SPECIFIC_PASSWORD",
            "APPLE_TEAM_ID",
        ):
            self.assertNotIn(secret_name, workflow)

    def test_release_notes_disclose_gatekeeper_warning(self):
        workflow = self.workflow_text()

        self.assertIn("not notarized by Apple", workflow)
        self.assertIn("Gatekeeper warning", workflow)

    def test_release_publishes_both_dmg_artifacts(self):
        workflow = self.workflow_text()

        self.assertIn("contents: write", workflow)
        self.assertIn("actions/upload-artifact", workflow)
        self.assertIn("actions/download-artifact", workflow)
        self.assertIn("gh release create", workflow)

    def test_release_frees_build_storage_before_creating_dmg(self):
        workflow = self.workflow_text()

        self.assertIn("- name: Reclaim build storage", workflow)
        cleanup = workflow.index("- name: Reclaim build storage")
        package = workflow.index("- name: Create ad-hoc signed DMG")

        self.assertLess(cleanup, package)
        self.assertIn('-derivedDataPath "$derived_data_path"', workflow)
        self.assertIn('rm -rf "$DERIVED_DATA_PATH"', workflow)
        self.assertIn('mv "$app_path" "$staging_path/PiWork.app"', workflow)
        self.assertIn('rm -rf "$ARCHIVE_PATH"', workflow)

    def test_release_preallocates_dmg_capacity(self):
        workflow = self.workflow_text()

        self.assertIn('staging_size_mb="$(du -sm "$staging_path" | awk', workflow)
        self.assertIn('dmg_size_mb="$((staging_size_mb + 256))"', workflow)
        self.assertIn('-size "${dmg_size_mb}m"', workflow)

    def test_release_cli_targets_repository_without_checkout(self):
        workflow = self.workflow_text()

        self.assertIn("GH_REPO: ${{ github.repository }}", workflow)

    def test_nested_executables_use_notarizable_signatures(self):
        project = PROJECT_PATH.read_text()
        hardened_signing_lines = [
            line
            for line in project.splitlines()
            if "/usr/bin/codesign" in line and "--options runtime" in line
        ]

        self.assertEqual(1, len(hardened_signing_lines))
        for line in hardened_signing_lines:
            self.assertIn("--timestamp", line)
            self.assertIn("--preserve-metadata=entitlements", line)

    def test_agent_host_lockfile_is_usable_without_private_registry_credentials(self):
        lockfile = AGENT_HOST_LOCK_PATH.read_text()

        self.assertFalse(
            ".codeartifact." in lockfile,
            "The Agent Host lockfile must use a registry available to clean CI runners.",
        )

    def test_workspace_keeps_the_native_single_background_contract(self):
        # Mirror the native regression's key invariant on CLT-only machines too,
        # where scripts/test-native.sh cannot execute the hosted XCTest suite.
        content = (REPOSITORY_ROOT / "PiWork/App/Root/ContentView.swift").read_text()
        review = (REPOSITORY_ROOT / "PiWork/Features/Changes/ProjectChangesView.swift").read_text()
        self.assertEqual(content.count("AppBackgroundGradient()"), 1)
        self.assertIn(".background {\n                AppBackgroundGradient()", content)
        self.assertNotIn(".containerBackground(", content)
        self.assertNotIn(".backgroundExtensionEffect()", content)
        self.assertNotIn("AppPalette.windowGradient", review)

    def test_project_menu_is_detail_scoped_without_window_growth(self):
        content = (REPOSITORY_ROOT / "PiWork/App/Root/ContentView.swift").read_text()
        review = (REPOSITORY_ROOT / "PiWork/Features/Changes/ProjectChangesView.swift").read_text()
        self.assertIn(".frame(minWidth: 900, minHeight: 600)", content)
        self.assertNotIn("? 1100 : 900", content)
        self.assertNotIn(".toolbar", review)
        self.assertNotIn("ToolbarItem", review)
        self.assertNotIn("HSplitView", review)
        self.assertNotIn("project-session-header", review)
        self.assertNotIn("sessionTitle", review)
        self.assertIn("ProjectSessionMenuOverlay(project: project", content)
        self.assertNotIn(".popover(", review)
        self.assertIn("showsPointer: false", review)
        self.assertIn(".padding(.top, 10)", review)
        self.assertIn(".background(WindowTitlebarControlRegion())", review)

    def test_app_stages_photon_wasm_and_checks_packaged_images(self):
        project = PROJECT_PATH.read_text()
        self.assertIn("node_modules/@silvia-odwyer/photon-node/photon_rs_bg.wasm", project)
        self.assertIn('cp "$HOST_PHOTON_SOURCE" "$HOST_DESTINATION_DIR/photon_rs_bg.wasm"', project)
        workflow = self.workflow_text()
        self.assertIn("scripts/test-runtime-images.ts", workflow)
        self.assertIn('Contents/Helpers/Bun/$host_arch/bun', workflow)
        self.assertIn('Contents/Resources/AgentHost/$host_arch/pi-work-agent-host', workflow)
        self.assertIn('mv AgentHost/node_modules "$RUNNER_TEMP/image-smoke-node_modules"', workflow)
        self.assertIn("trap '", workflow)

    def test_agent_is_only_released_and_updated_with_the_app(self):
        self.assertFalse(
            (REPOSITORY_ROOT / ".github/workflows/release-agent-runtime.yml").exists()
        )
        app = (REPOSITORY_ROOT / "PiWork/App/PiWorkApp.swift").read_text()
        self.assertIn("let service = try AgentHostService.bundled()", app)
        self.assertNotIn("AgentRuntimeStore.applicationDefault()", app)
        service = (REPOSITORY_ROOT / "PiWork/Core/Agent/AgentHostService.swift").read_text()
        bundled_factory = service.split("static func bundled()", 1)[1].split("private let executableURL", 1)[0]
        self.assertNotIn("runtimeStore", bundled_factory)
        controller = (REPOSITORY_ROOT / "PiWork/Core/Update/AgentRuntimeUpdateController.swift").read_text()
        self.assertNotIn("AgentRuntimeInstaller", controller)
        for action in ["checkForUpdates", "installUpdate", "cancelPending", "rollback"]:
            self.assertNotIn("func " + action, controller)
        settings = (REPOSITORY_ROOT / "PiWork/Features/Auth/Views/ModelProviderSettingsView.swift").read_text()
        version_row = settings.split("private struct PiCodingAgentVersionSettingsRow", 1)[1].split("private struct AppUpdateSettingsRow", 1)[0]
        self.assertIn("currentPiVersion", version_row)
        self.assertNotIn("Button(", version_row)

    def test_native_dependencies_are_prepared_for_parallel_test_and_package_jobs(self):
        workflow = self.workflow_text()
        tests = self.job_text("test")
        packages = self.job_text("package")
        self.assertEqual(workflow.count("uses: ./.github/actions/prepare-macos-dependencies"), 2)
        self.assertEqual(workflow.count('-clonedSourcePackagesDirPath "$SWIFT_PACKAGE_CACHE_PATH"'), 2)
        self.assertEqual(workflow.count("-disableAutomaticPackageResolution"), 2)
        self.assertEqual(workflow.count("-onlyUsePackageVersionsFromResolvedFile"), 2)
        for job, terminal_step in [(tests, "Run application tests"), (packages, "Build archive")]:
            self.assertLess(job.index("Generate Xcode project"), job.index("Prepare native dependencies"))
            self.assertLess(job.index("Prepare native dependencies"), job.index(terminal_step))

    def test_checks_are_individually_timed_without_removing_architecture_coverage(self):
        workflow = self.workflow_text()
        for name in ["Type-check Agent Host", "Run Agent Host tests", "Check runtime packaging and release workflow",
                     "Check application updates", "Check project changes", "Check agent runtime recovery"]:
            self.assertIn(f"- name: {name}", workflow)
        for command in ["bun run typecheck", "bun test", "bash scripts/test-app-updates.sh",
                        "bash scripts/test-project-changes.sh", "bash scripts/test-agent-runtime.sh"]:
            self.assertEqual(workflow.count(command), 1)
        self.assertIn("scripts/test_ci_dependencies.py", workflow)
        self.assertIn("needs: [validate, test, package]", workflow)
        self.assertNotIn("continue-on-error: true", workflow)

    def test_xcode_timing_logs_are_kept_even_when_a_build_fails(self):
        workflow = self.workflow_text()
        self.assertEqual(workflow.count("-showBuildTimingSummary"), 2)
        self.assertEqual(workflow.count("set -o pipefail"), 2)
        self.assertIn('tee "$RUNNER_TEMP/BuildDiagnostics/application-tests.log"', workflow)
        self.assertIn('tee "$RUNNER_TEMP/BuildDiagnostics/archive.log"', workflow)
        diagnostics = workflow.split("- name: Upload build diagnostics", 1)[1].split("- name:", 1)[0]
        self.assertIn("if: always()", diagnostics)
        self.assertIn("PiWorkBuildDiagnostics-${{ matrix.suffix }}", diagnostics)
        # Diagnostics must not match the release's PiWork-* DMG download pattern.
        self.assertNotIn("name: PiWork-", diagnostics)

    def test_shared_bun_runs_the_agent_bundle_without_project_configuration(self):
        project = PROJECT_PATH.read_text()
        package = AGENT_HOST_PACKAGE_PATH.read_text()
        workflow = self.workflow_text()
        service = (REPOSITORY_ROOT / "PiWork/Core/Agent/AgentHostService.swift").read_text()
        fetch_script = (REPOSITORY_ROOT / "scripts/fetch-bun-binary.sh").read_text()
        preview_script = (REPOSITORY_ROOT / "scripts/build-computer-use-preview.sh").read_text()

        build_script = (REPOSITORY_ROOT / "AgentHost/scripts/build-host.ts").read_text()
        self.assertIn("scripts/build-host.ts", project)
        self.assertIn('"build": "bun scripts/build-host.ts', package)
        self.assertIn('target: "bun"', build_script)
        self.assertIn("portable-photon-wasm", build_script)
        self.assertIn("PI_WORK_AGENT_HOST_RESOURCE_DIR", build_script)
        self.assertNotIn("|| __dirname", build_script)
        self.assertIn("Agent Host bundle contains a build-machine path", workflow)
        self.assertNotIn("build --compile", project)
        self.assertNotIn("build --compile", package)
        self.assertNotIn("build --compile", preview_script)
        self.assertIn("scripts/build-host.ts", preview_script)
        self.assertIn("Contents/Helpers/Bun", preview_script)
        self.assertIn("arguments: AgentHostExecutable.bunArguments(hostURL: hostURL)", service)
        self.assertEqual(workflow.count("bun-version: 1.4.2"), 3)
        self.assertIn('BUN_VERSION="${1:-1.4.2}"', fetch_script)
        self.assertIn('"packageManager": "bun@1.4.2"', package)
        self.assertIn('"@types/bun": "1.4.2"', package)


if __name__ == "__main__":
    unittest.main()
