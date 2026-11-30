package com.openminis.app.sandbox.offload

import android.content.Context
import com.openminis.app.offload.RootManager
import com.openminis.app.sandbox.NativeOffloadHandler
import com.openminis.app.sandbox.NativeOffloadRequest
import com.openminis.app.sandbox.NativeOffloadResult
import org.json.JSONObject

/**
 * [T-android-root-channel] `android-root-cli` — uid 0 execution from inside
 * the PRoot sandbox.
 *
 * Same shape as [ShizukuOffloadHandler] and registered the same way, but the
 * backing channel is [RootManager] (real `su`), not the Shizuku binder. The
 * guest invokes the name, proot rewrites the execve, and this handler runs
 * the command with host-side uid 0.
 *
 * Subcommands:
 *   exec <cmd> [args...]   run a command as uid 0 (argv-safe, no shell)
 *   sh   <script>          run a script through `sh -c` (pipes / redirects)
 *   id                     report the resolved identity + manager type
 *   service status|ping    channel state without requiring READY
 *   file  read|write|ls|rm host-file operations with root permissions
 *   --help, --version
 *
 * Every subcommand except `service` needs a READY channel, and every
 * subcommand at all must pass the `root_cli` permission gate — root is the
 * widest capability this app can hold, so it is opt-in, never default.
 */
class RootOffloadHandler(private val context: Context) : NativeOffloadHandler {

    override fun handle(request: NativeOffloadRequest): NativeOffloadResult {
        val argv = request.argv.drop(1)

        if (argv.isEmpty() || argv[0] in HELP_FLAGS) return ok(HELP)
        if (argv[0] == "--version") return ok("android-root-cli 1.0 (T-android-root-channel)")

        val group = argv[0]
        val rest = argv.drop(1)

        // State reporting never needs the channel, so it stays available to
        // let the agent diagnose "why did my command fail".
        if (group == "service") return handleService(rest)

        if (!OffloadGate.allow("root_cli", "android-root-cli", request)) {
            return err(
                "PERMISSION_DENIED",
                "Agent is not allowed to use android-root-cli. Open Settings → Permissions → Integrations to change.",
            )
        }

        // Probe on demand: a user can grant root while the app is running,
        // and a single cached DENIED would otherwise stick for the process
        // lifetime.
        val snap = if (RootManager.isReady()) RootManager.lastKnown() else RootManager.probe()
        when (snap.state) {
            RootManager.State.READY -> Unit
            RootManager.State.NO_SU_BINARY -> return err(
                "ROOT_UNAVAILABLE",
                "Device is not rooted — no su binary found. This channel needs Magisk, KernelSU or APatch. " +
                    "For shell-level access without root, use android-shizuku-cli instead.",
            )
            RootManager.State.DENIED -> return err(
                "ROOT_DENIED",
                "su exists (${snap.suPath}) but the request was not granted: ${snap.detail}. " +
                    "Open your root manager app and approve Minis (or set it to auto-grant).",
            )
            RootManager.State.BROKEN -> return err(
                "ROOT_BROKEN",
                "su channel is unusable: ${snap.detail}",
            )
        }

        return try {
            when (group) {
                "exec" -> handleExec(rest)
                "sh" -> handleSh(rest)
                "id" -> handleId(snap)
                "file" -> handleFile(rest)
                else -> err("BAD_ARGS", "unknown subcommand '$group'. Run android-root-cli --help")
            }
        } catch (t: Throwable) {
            err("INTERNAL", "${t::class.java.simpleName}: ${t.message}")
        }
    }

    // --- subcommands ---------------------------------------------------

    private fun handleService(rest: List<String>): NativeOffloadResult {
        val sub = rest.firstOrNull() ?: "status"
        val snap = RootManager.lastKnown()
        if (sub == "ping") {
            return if (snap.state == RootManager.State.READY) ok("pong") else ok("down")
        }
        val body = JSONObject()
            .put("state", snap.state.name.lowercase())
            .put("su_path", snap.suPath ?: JSONObject.NULL)
            .put("detail", snap.detail)
            .put("manager", when {
                snap.isKernelSu -> "kernelsu"
                snap.isAPatch -> "apatch"
                snap.suPath != null -> "unknown"
                else -> "none"
            })
            .put("probed", snap.state != RootManager.State.NO_SU_BINARY || snap.detail != "not probed yet")
        return ok(body.toString(2))
    }

    private fun handleId(snap: RootManager.Snapshot): NativeOffloadResult {
        // `id` itself proves the round trip; the snapshot fields explain it.
        val r = RootManager.runRoot(listOf("id"), timeoutMs = 8_000L)
        if (!r.isSuccess) return err("ROOT_FAILED", r.stderr.ifBlank { "exit ${r.exitCode}" })
        val manager = when {
            snap.isKernelSu -> "KernelSU"
            snap.isAPatch -> "APatch"
            else -> "Magisk/other"
        }
        return ok("${r.stdout.trim()}\nmanager: $manager\nsu: ${snap.suPath}\n")
    }

    private fun handleExec(argv: List<String>): NativeOffloadResult {
        val cleaned = stripTimeout(argv)
        if (cleaned.isEmpty()) return err("BAD_ARGS", "usage: android-root-cli exec <cmd> [args...]")
        return passthrough(RootManager.runRoot(cleaned, timeoutMs = extractTimeout(argv)))
    }

    private fun handleSh(argv: List<String>): NativeOffloadResult {
        val script = argv.joinToString(" ")
        if (script.isBlank()) return err("BAD_ARGS", "usage: android-root-cli sh <script>")
        return passthrough(RootManager.runRootShell(script, timeoutMs = extractTimeout(argv)))
    }

    private fun handleFile(argv: List<String>): NativeOffloadResult {
        val op = argv.firstOrNull() ?: return err("BAD_ARGS", "usage: android-root-cli file read|write|ls|rm <path> [content]")
        val path = argv.getOrNull(1) ?: return err("BAD_ARGS", "missing <path>")
        if (!path.startsWith("/")) return err("BAD_ARGS", "path must be absolute")
        return when (op) {
            "ls" -> passthrough(RootManager.runRoot(listOf("ls", "-la", path)))
            "read" -> passthrough(RootManager.runRoot(listOf("cat", path)))
            "rm" -> passthrough(RootManager.runRoot(listOf("rm", "-f", path)))
            "write" -> {
                val content = argv.drop(2).joinToString(" ")
                if (content.isEmpty()) return err("BAD_ARGS", "usage: android-root-cli file write <path> <content>")
                // Base64 the payload: the content can contain quotes, newlines
                // and shell metacharacters that no amount of quoting survives
                // reliably across three shells (proot guest → handler → su sh).
                val b64 = android.util.Base64.encodeToString(
                    content.toByteArray(Charsets.UTF_8),
                    android.util.Base64.NO_WRAP,
                )
                passthrough(
                    RootManager.runRootShell(
                        "echo '$b64' | base64 -d > ${shellQuote(path)}",
                    ),
                )
            }
            else -> err("BAD_ARGS", "unknown file op '$op'")
        }
    }

    // --- helpers -------------------------------------------------------

    /**
     * `--timeout <seconds>` anywhere in argv is consumed, not forwarded.
     * Returns milliseconds clamped by [RootManager].
     */
    private fun extractTimeout(argv: List<String>): Long {
        val idx = argv.indexOf("--timeout")
        if (idx == -1 || idx + 1 >= argv.size) return RootManager.DEFAULT_TIMEOUT_MS
        val secs = argv[idx + 1].toLongOrNull() ?: return RootManager.DEFAULT_TIMEOUT_MS
        return (secs * 1000L).coerceIn(1_000L, RootManager.MAX_TIMEOUT_MS)
    }

    private fun stripTimeout(argv: List<String>): List<String> {
        val idx = argv.indexOf("--timeout")
        if (idx == -1) return argv
        return argv.filterIndexed { i, _ -> i != idx && i != idx + 1 }
    }

    /** Exit code + merged output, so a pipe in the guest sees the real result. */
    private fun passthrough(r: RootManager.ProcessResult): NativeOffloadResult {
        val sb = StringBuilder()
        if (r.stdout.isNotEmpty()) sb.append(r.stdout).append('\n')
        if (r.stderr.isNotEmpty()) sb.append(r.stderr).append('\n')
        if (sb.isEmpty()) sb.append("(no output)\n")
        sb.append("[exit ${r.exitCode}]")
        return NativeOffloadResult(r.exitCode, sb.toString())
    }

    private fun ok(body: String) = NativeOffloadResult(0, body.ensureTrailingNewline())

    private fun err(code: String, message: String): NativeOffloadResult {
        val envelope = JSONObject()
            .put("error", code)
            .put("message", message)
        return NativeOffloadResult(1, envelope.toString(2) + "\n")
    }

    private fun String.ensureTrailingNewline(): String = if (endsWith("\n")) this else this + "\n"

    private fun shellQuote(s: String): String =
        "\"" + s.replace("\\", "\\\\").replace("\"", "\\\"").replace("$", "\\$").replace("`", "\\`") + "\""

    companion object {
        private val HELP_FLAGS = setOf("--help", "-h", "help")

        private val HELP = """
android-root-cli — run commands as uid 0 on the host Android device.

The PRoot sandbox is a fake root: `id` there reports 0, but the kernel still
sees the app uid. This CLI escapes that: it hands the command to the real
su binary on the host, so file modes, mounts and app-private paths behave as
they would from `adb root`.

SUBCOMMANDS
  exec <cmd> [args...]        run argv as root (no shell interpretation)
  sh <script>                 run a script via `sh -c` (pipes, &&, redirects)
  id                          show resolved uid + which root manager answered
  file read <path>            cat a host file (e.g. /data/data/<pkg>/...)
  file write <path> <text>    write a host file as root
  file ls <path>              ls -la a host path
  file rm <path>              remove a host file
  service status | ping       channel state without needing root

FLAGS
  --timeout <seconds>         per-command wall clock (default 15, max 300)
  --help                      this text

EXAMPLES
  android-root-cli id
  android-root-cli exec ls /data/data
  android-root-cli sh 'pm list packages -3 | head'
  android-root-cli file read /data/data/com.android.settings/shared_prefs/x.xml
  android-root-cli exec --timeout 60 find /data/adb -name '*.db'

NOTES
  • First use pops the root manager's approval dialog. Choose "Allow" and the
    grant persists for the manager's own TTL.
  • Every call is gated by Settings → Permissions → Integrations → root_cli.
    Default is NOT_ALLOWED; the agent cannot self-authorize.
  • Requires Magisk / KernelSU / APatch. Unrooted devices should use
    android-shizuku-cli (uid 2000) instead.
""".trimIndent() + "\n"
    }
}
