package com.openminis.app.offload

import com.openminis.app.logging.AppLogger
import java.io.File
import java.util.concurrent.TimeUnit

/**
 * [T-android-root-channel] Real-root execution channel.
 *
 * Sibling of [ShizukuManager], NOT a replacement: Shizuku gives uid 2000
 * (shell), this gives uid 0. Both feed the same `android-*-cli` offload
 * surface, so the agent picks whichever the device actually supports.
 *
 * Why a separate class instead of adding a case to ShizukuManager:
 * the two channels have completely different failure modes. Shizuku is a
 * binder that either exists or does not; `su` is an executable whose
 * presence means nothing until you actually invoke it, because Magisk /
 * KernelSU / APatch each answer through their own manager app and each can
 * silently deny the request. So state detection here is **execution-first**:
 * we run `su -c id -u` once, and only a real `0` on stdout counts as READY.
 * No package scan, no heuristic.
 *
 * PRoot sandbox note: this class runs on the HOST side (the app process),
 * not inside the Alpine rootfs. The sandboxed guest reaches it through the
 * `android-root-cli` native_offload handler, because a proot tracee is
 * ptrace-controlled and cannot itself fork a setuid-root helper.
 */
object RootManager {

    private const val TAG = "RootManager"

    /** Where each known root implementation puts its `su`. Order = probe order. */
    private val SU_CANDIDATES = listOf(
        "/system/bin/su",
        "/system/xbin/su",
        "/sbin/su",
        "/su/bin/su",
        "/debug_ramdisk/su",
        "/data/adb/ksu/bin/su",
        "/data/adb/ap/bin/su",
    )

    /** Default wall clock for a root command. Root work is I/O bound, not CPU. */
    const val DEFAULT_TIMEOUT_MS = 15_000L

    /** Hard ceiling — a wedged su must not pin an offload worker forever. */
    const val MAX_TIMEOUT_MS = 300_000L

    enum class State {
        /** `su` ran and returned uid 0. Usable. */
        READY,

        /** No `su` binary anywhere on the probe list. Device is not rooted. */
        NO_SU_BINARY,

        /** `su` exists but the manager denied us (or nobody answered the prompt). */
        DENIED,

        /** `su` exists but the invocation failed for another reason. */
        BROKEN,
    }

    data class Snapshot(
        val state: State,
        /** Resolved `su` path, when one was found. */
        val suPath: String? = null,
        /** Human-readable reason, for the UI status row and CLI envelopes. */
        val detail: String = "",
        /** True when the manager reports itself as KernelSU (metadata only). */
        val isKernelSu: Boolean = false,
        /** True when the manager reports itself as APatch. */
        val isAPatch: Boolean = false,
    )

    data class ProcessResult(
        val exitCode: Int,
        val stdout: String,
        val stderr: String,
    ) {
        /** True when the command both ran and finished cleanly. */
        val isSuccess: Boolean get() = exitCode == 0
    }

    @Volatile
    private var cached: Snapshot? = null

    /**
     * The `su` we resolved during the last probe. Kept separately from
     * [cached] because [runRoot] needs it *during* a probe, before there is a
     * snapshot to read it from — otherwise the very first `su -c id -u` would
     * fall back to a bare "su" that is not on the app's PATH.
     */
    @Volatile
    private var resolvedSu: String? = null

    /** Cheap: returns the last snapshot without touching `su`. */
    fun lastKnown(): Snapshot = cached ?: Snapshot(State.NO_SU_BINARY, detail = "not probed yet")

    /**
     * Probe the device for a working root channel.
     *
     * Costs one `su` exec (~20-80 ms when already authorized, up to the
     * manager's prompt timeout when not). Call it from a background thread and
     * cache the result; do not call it per-command.
     */
    fun probe(): Snapshot {
        val suPath = resolveSu()
        if (suPath == null) {
            val snap = Snapshot(
                State.NO_SU_BINARY,
                detail = "no su binary found (probed ${SU_CANDIDATES.size} paths + PATH)",
            )
            cached = snap
            AppLogger.info(TAG, "[Root] probe -> NO_SU_BINARY (${snap.detail})")
            return snap
        }
        resolvedSu = suPath

        val result = runRoot(listOf("id", "-u"), timeoutMs = 8_000L)
        val uid = result.stdout.trim()

        val snap = when {
            result.exitCode == 0 && uid == "0" -> Snapshot(
                state = State.READY,
                suPath = suPath,
                detail = "uid 0 via $suPath",
                isKernelSu = File("/data/adb/ksu").isDirectory,
                isAPatch = File("/data/adb/ap").isDirectory,
            )
            isDenial(result) -> Snapshot(
                state = State.DENIED,
                suPath = suPath,
                detail = "su present but not granted: ${result.stderr.ifBlank { "exit ${result.exitCode}" }}",
            )
            else -> Snapshot(
                state = State.BROKEN,
                suPath = suPath,
                detail = "su exited ${result.exitCode}: ${result.stderr.ifBlank { uid }}",
            )
        }

        cached = snap
        AppLogger.info(TAG, "[Root] probe -> ${snap.state} (${snap.detail})")
        return snap
    }

    fun isReady(): Boolean = lastKnown().state == State.READY

    /** Drop the cached snapshot so the next [probe] re-runs `su`. */
    fun refresh(): Snapshot = probe()

    fun invalidate() {
        cached = null
        resolvedSu = null
    }

    /**
     * Find a `su` we can actually exec.
     *
     * `canExecute()` alone is not enough: on some ROMs the app uid cannot
     * stat the manager's trampoline even though exec succeeds, so a bare
     * PATH lookup is the second opinion. Returning the *path* (not a bool)
     * means [runRoot] never guesses.
     */
    private fun resolveSu(): String? {
        SU_CANDIDATES.firstOrNull { path ->
            runCatching { File(path).canExecute() }.getOrDefault(false)
        }?.let { return it }

        // Second opinion: let sh resolve it on PATH.
        val onPath = runCatching {
            val p = ProcessBuilder("/system/bin/sh", "-c", "command -v su")
                .redirectErrorStream(true)
                .start()
            val ok = p.waitFor(2, TimeUnit.SECONDS)
            val text = if (ok && p.exitValue() == 0) {
                p.inputStream.bufferedReader().readText().lineSequence().firstOrNull()?.trim()
            } else {
                null
            }
            p.destroy()
            text
        }.getOrNull()

        if (!onPath.isNullOrEmpty()) return onPath

        // Last resort: `su` exists on PATH but `command -v` was blocked.
        return SU_CANDIDATES.firstOrNull { runCatching { File(it).exists() }.getOrDefault(false) }
    }

    /** Magisk/KernelSU/APatch all phrase a refusal differently; match loosely. */
    private fun isDenial(r: ProcessResult): Boolean {
        if (r.exitCode == 255) return true
        val e = r.stderr.lowercase()
        return e.contains("denied") || e.contains("permission") || e.contains("not allowed")
    }

    /**
     * Run `argv` as uid 0.
     *
     * @param argv command and arguments, already split — do NOT pass a shell
     *   string here. Each element is re-quoted for `su -c`, so spaces, quotes
     *   and `$` inside a single argument survive intact.
     * @param timeoutMs clamped to [MAX_TIMEOUT_MS]; on expiry the process is
     *   destroyed and exit code 124 (coreutils `timeout` convention) returned.
     */
    fun runRoot(
        argv: List<String>,
        env: Map<String, String>? = null,
        cwd: String? = null,
        timeoutMs: Long = DEFAULT_TIMEOUT_MS,
    ): ProcessResult {
        require(argv.isNotEmpty()) { "runRoot needs at least one argument" }
        val timeout = timeoutMs.coerceIn(1_000L, MAX_TIMEOUT_MS)
        val su = resolvedSu ?: resolveSu() ?: "su"

        // `su -c` still goes through the guest shell, so argv must be quoted
        // for /system/bin/sh. shellQuote keeps each element atomic; a plain
        // join(" ") would let `;` inside an argument run a second command.
        var script = argv.joinToString(" ") { shellQuote(it) }
        if (cwd != null) script = "cd ${shellQuote(cwd)} && $script"

        val cmd = listOf(su, "-c", script)

        return try {
            val pb = ProcessBuilder(cmd)
            env?.forEach { (k, v) -> pb.environment()[k] = v }

            val proc = pb.start()
            val out = StringBuilder()
            val err = StringBuilder()

            val outThread = Thread {
                runCatching {
                    proc.inputStream.bufferedReader().forEachLine {
                        synchronized(out) { out.append(it).append('\n') }
                    }
                }
            }
            val errThread = Thread {
                runCatching {
                    proc.errorStream.bufferedReader().forEachLine {
                        synchronized(err) { err.append(it).append('\n') }
                    }
                }
            }
            outThread.isDaemon = true
            errThread.isDaemon = true
            outThread.name = "root-out-" + System.nanoTime()
            errThread.name = "root-err-" + System.nanoTime()
            outThread.start()
            errThread.start()

            val exited = runCatching { proc.waitFor(timeout, TimeUnit.MILLISECONDS) }.getOrDefault(false)

            if (!exited) {
                runCatching { proc.destroyForcibly() }
                runCatching { outThread.join(2_000) }
                runCatching { errThread.join(2_000) }
                return ProcessResult(124, out.toString().trimEnd('\n'), err.toString().trimEnd('\n'))
            }

            runCatching { outThread.join(3_000) }
            runCatching { errThread.join(3_000) }
            val rc = runCatching { proc.exitValue() }.getOrDefault(-1)
            ProcessResult(rc, out.toString().trimEnd('\n'), err.toString().trimEnd('\n'))
        } catch (t: Throwable) {
            AppLogger.warning(TAG, "runRoot failed: ${t::class.java.simpleName} ${t.message}")
            ProcessResult(1, "", "root exec failed: ${t.message ?: t::class.java.simpleName}")
        }
    }

    /** Run a shell script as root (the escape hatch for pipes and redirects). */
    fun runRootShell(
        script: String,
        timeoutMs: Long = DEFAULT_TIMEOUT_MS,
    ): ProcessResult = runRoot(listOf("sh", "-c", script), timeoutMs = timeoutMs)

    /**
     * POSIX single-quote a string: `it's` -> `'it'\''s'`.
     * Everything else inside single quotes is literal in sh.
     */
    private fun shellQuote(s: String): String {
        if (s.isEmpty()) return "''"
        if (s.all { it.isLetterOrDigit() || it in "._-/:=@,+%" }) return s
        return "'" + s.replace("'", "'\\''") + "'"
    }
}
