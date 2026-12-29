package com.oltpbenchmark;

import com.oltpbenchmark.api.Procedure.UserAbortException;
import com.oltpbenchmark.types.State;
import com.oltpbenchmark.types.TransactionStatus;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileOutputStream;
import java.io.FileReader;
import java.io.IOException;
import java.io.PrintWriter;
import java.io.StringWriter;
import java.io.SyncFailedException;
import java.lang.management.GarbageCollectorMXBean;
import java.lang.management.ManagementFactory;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.sql.Connection;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.Locale;
import java.util.Map;
import java.util.TreeMap;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Deterministic transaction-count state machine, telemetry collector,
 * direct /dev/console JSON marker emitter, and lock-safe NEMU trap driver
 * for ss-pg-benchbase (SMALLBANK, SIBENCH, TWITTER, YCSB).
 */
public final class FactoryPgBenchBase {

    public static final class FactoryAbortError extends Error {
        private static final long serialVersionUID = 1L;
        private final String trapCode;

        public FactoryAbortError(String trapCode, String message, Throwable cause) {
            super(message, cause);
            this.trapCode = trapCode;
        }

        public String getTrapCode() {
            return trapCode;
        }
    }

    private static final class TxnCounter {
        long count;
        long ok;
        long userAborts;
        long rowsTotal;
        long emptyCount;

        void record(boolean isOk, long rows) {
            count++;
            if (isOk) {
                ok++;
                rowsTotal += rows;
                if (rows <= 0) {
                    emptyCount++;
                }
            } else {
                userAborts++;
            }
        }
    }

    private static final class HalfCounter {
        long txns;
        long ok;
        long userAborts;
        long rowsTotal;
        long emptyCount;
        long startNs = -1L;
        long endNs = -1L;
        final TreeMap<String, TxnCounter> byTxn = new TreeMap<>();

        void record(String txnName, boolean isOk, long rows, long nowNs) {
            if (startNs < 0L) {
                startNs = nowNs;
            }
            endNs = nowNs;
            txns++;
            if (isOk) {
                ok++;
                rowsTotal += rows;
                if (rows <= 0) {
                    emptyCount++;
                }
            } else {
                userAborts++;
            }
            TxnCounter tc = byTxn.computeIfAbsent(txnName, k -> new TxnCounter());
            tc.record(isOk, rows);
        }

        long elapsedMs() {
            if (startNs < 0L || endNs < startNs) {
                return 0L;
            }
            return (endNs - startNs) / 1_000_000L;
        }
    }

    public static final long MIN_MEM_AVAILABLE_KIB = 4194304L; // 4 GiB
    public static final long DEFAULT_MEM_SAMPLE_STRIDE = 250L;

    private static volatile BenchmarkState testStateRef = null;
    private static final Object SIGNAL_LOCK = new Object();

    private static final AtomicLong failedRequests = new AtomicLong(0L);
    private static final AtomicLong warmupInternalRetries = new AtomicLong(0L);
    private static final AtomicLong measureInternalRetries = new AtomicLong(0L);
    private static final AtomicBoolean failedOnce = new AtomicBoolean(false);
    private static final AtomicBoolean warmupCompletedFlag = new AtomicBoolean(false);
    private static final AtomicBoolean roiCompletedFlag = new AtomicBoolean(false);

    // Per-attempt row tracking (cleared at start of every retry attempt in Worker.doWork)
    private static final ThreadLocal<Long> attemptRows = ThreadLocal.withInitial(() -> -1L);

    // Single-terminal deterministic counters (also guarded for visibility)
    private static long warmupOk = 0L;
    private static long warmupUserAborts = 0L;
    private static long warmupStartNs = -1L;
    private static long warmupMidNs = -1L;
    private static long warmupEndNs = -1L;

    private static volatile long measureStartNs = -1L;
    private static long measureOk = 0L;
    private static long measureUserAborts = 0L;

    private static long warmupEndPgBlksHit = 0L;
    private static long warmupEndPgBlksRead = 0L;

    // Deterministic synchronous resource-watermark state (no async wall-clock thread)
    private static boolean shellWatermarksLoaded = false;
    private static long totalCompletedForSampling = 0L;
    private static long minMemAvailableKib = Long.MAX_VALUE;
    private static double maxWorkUsedPct = 0.0;
    private static long maxPgdataWalKib = 0L;
    private static long lastMemAvailableKib = 0L;
    private static long lastWorkUsedKib = 0L;
    private static long lastWorkTotalKib = 0L;
    private static double lastWorkUsedPct = 0.0;
    private static long lastPgdataWalKib = 0L;
    private static long lastPgWalOnlyKib = 0L;
    private static boolean lowMemLogged = false;

    private static final TreeMap<String, TxnCounter> txnStats = new TreeMap<>();
    private static final HalfCounter firstHalf = new HalfCounter();
    private static final HalfCounter secondHalf = new HalfCounter();

    private FactoryPgBenchBase() {}

    public static boolean isCountMode() {
        return Boolean.parseBoolean(System.getProperty("ss.pg.count_mode", "false"));
    }

    public static String getWorkloadId() {
        return System.getProperty("ss.pg.workload", "ss-pg-unknown");
    }

    public static String getCaseName() {
        return System.getProperty("ss.pg.case", "UNKNOWN").toUpperCase(Locale.ROOT);
    }

    public static long getWarmupTxns() {
        long v = Long.parseLong(System.getProperty("ss.pg.warmup_txns", "0"));
        if (v <= 0) {
            throw new IllegalStateException("ss.pg.warmup_txns must be > 0, got " + v);
        }
        return v;
    }

    public static long getRoiTxns() {
        long v = Long.parseLong(System.getProperty("ss.pg.roi_txns", "0"));
        if (v <= 0) {
            throw new IllegalStateException("ss.pg.roi_txns must be > 0, got " + v);
        }
        return v;
    }

    public static boolean isTrapMustHalt() {
        return Boolean.parseBoolean(System.getProperty("ss.pg.trap_must_halt", "true"));
    }

    public static boolean isProfiling() {
        return !"0".equals(System.getProperty("ss.pg.profiling", "1"));
    }

    public static boolean hasFailed() {
        return failedOnce.get();
    }

    public static long getMemSampleStride() {
        long v = Long.parseLong(
                System.getProperty("ss.pg.mem_sample_stride", Long.toString(DEFAULT_MEM_SAMPLE_STRIDE)));
        return Math.max(1L, v);
    }

    /** Reset all static state (intended for unit tests running multiple scenarios in one JVM). */
    public static void resetForTesting() {
        testStateRef = null;
        failedRequests.set(0L);
        warmupInternalRetries.set(0L);
        measureInternalRetries.set(0L);
        failedOnce.set(false);
        warmupCompletedFlag.set(false);
        roiCompletedFlag.set(false);
        attemptRows.set(-1L);
        warmupOk = 0L;
        warmupUserAborts = 0L;
        warmupStartNs = -1L;
        warmupMidNs = -1L;
        warmupEndNs = -1L;
        measureStartNs = -1L;
        measureOk = 0L;
        measureUserAborts = 0L;
        warmupEndPgBlksHit = 0L;
        warmupEndPgBlksRead = 0L;
        shellWatermarksLoaded = false;
        totalCompletedForSampling = 0L;
        minMemAvailableKib = Long.MAX_VALUE;
        maxWorkUsedPct = 0.0;
        maxPgdataWalKib = 0L;
        lastMemAvailableKib = 0L;
        lastWorkUsedKib = 0L;
        lastWorkTotalKib = 0L;
        lastWorkUsedPct = 0.0;
        lastPgdataWalKib = 0L;
        lastPgWalOnlyKib = 0L;
        lowMemLogged = false;
        txnStats.clear();
        firstHalf.txns = 0L;
        firstHalf.ok = 0L;
        firstHalf.userAborts = 0L;
        firstHalf.rowsTotal = 0L;
        firstHalf.emptyCount = 0L;
        firstHalf.startNs = -1L;
        firstHalf.endNs = -1L;
        firstHalf.byTxn.clear();
        secondHalf.txns = 0L;
        secondHalf.ok = 0L;
        secondHalf.userAborts = 0L;
        secondHalf.rowsTotal = 0L;
        secondHalf.emptyCount = 0L;
        secondHalf.startNs = -1L;
        secondHalf.endNs = -1L;
        secondHalf.byTxn.clear();
    }

    public static void registerTestState(BenchmarkState testState) {
        testStateRef = testState;
        if (isCountMode()) {
            // Validate required config properties up front.
            getWarmupTxns();
            getRoiTxns();
            String c = getCaseName();
            if (!"SMALLBANK".equals(c) && !"SIBENCH".equals(c)
                    && !"TWITTER".equals(c) && !"YCSB".equals(c)) {
                failImmediately("Invalid ss.pg.case: " + c, null);
            }
            loadShellWatermarksIfNeeded();
        }
    }

    public static long getMeasureStartNs() {
        return measureStartNs;
    }

    public static long getMeasuredCompleted() {
        return measureOk + measureUserAborts;
    }

    public static boolean isRoiFinished() {
        return roiCompletedFlag.get();
    }

    public static void awaitSignal(long timeoutMs) throws InterruptedException {
        synchronized (SIGNAL_LOCK) {
            if (roiCompletedFlag.get() || failedOnce.get()) {
                return;
            }
            SIGNAL_LOCK.wait(timeoutMs);
        }
    }

    private static void notifyMonitor() {
        synchronized (SIGNAL_LOCK) {
            SIGNAL_LOCK.notifyAll();
        }
    }

    public static void resetAttemptRows() {
        attemptRows.set(-1L);
    }

    public static void recordTxnRows(String txnName, long rows) {
        if (!isCountMode()) {
            return;
        }
        attemptRows.set(Math.max(0L, rows));
    }

    public static void recordInternalRetry(State currentState) {
        if (!isCountMode()) {
            return;
        }
        if (currentState == State.WARMUP) {
            warmupInternalRetries.incrementAndGet();
        } else {
            measureInternalRetries.incrementAndGet();
        }
    }

    /**
     * Strictly classify UserAbortException:
     * Only SmallBank explicit insufficient-funds aborts are valid user_aborts:
     * - SendPayment: "Insufficient checking funds for customer #<id>"
     * - TransactSavings: "Negative savings balance for customer #<id>"
     * Missing accounts ("Invalid account '...'"), missing balance rows ("No ... for customer #..."),
     * null messages, or ANY UserAbortException in SIBENCH/TWITTER/YCSB are hard failures.
     */
    public static boolean isAllowedUserAbort(UserAbortException ex) {
        if (ex == null) {
            return false;
        }
        if (!"SMALLBANK".equals(getCaseName())) {
            return false;
        }
        String msg = ex.getMessage();
        if (msg == null) {
            return false;
        }
        boolean insufficientFunds = msg.startsWith("Insufficient ") && msg.contains(" funds for customer #");
        boolean negativeBalance = msg.startsWith("Negative ") && msg.contains(" balance for customer #");
        return insufficientFunds || negativeBalance;
    }

    /**
     * Called by Worker.run() after each completed transaction, strictly OUTSIDE any monitor lock.
     * Returns true when ROI has completed and the worker should terminate its loop.
     */
    public static boolean onTransactionCompleted(
            State preState,
            String txnName,
            TransactionStatus outcome,
            Connection conn) {
        if (!isCountMode()) {
            return false;
        }
        assertNoLocksHeld();

        if (outcome != TransactionStatus.SUCCESS && outcome != TransactionStatus.USER_ABORTED) {
            failImmediately("Disallowed final transaction outcome=" + outcome + " txn=" + txnName, null);
            return true;
        }
        if (outcome == TransactionStatus.USER_ABORTED && !"SMALLBANK".equals(getCaseName())) {
            failImmediately("Unexpected USER_ABORTED in non-SmallBank case=" + getCaseName() + " txn=" + txnName, null);
            return true;
        }

        long nowNs = System.nanoTime();
        long recordedRows = attemptRows.get();
        attemptRows.set(-1L);
        if ("SMALLBANK".equals(getCaseName()) && outcome == TransactionStatus.SUCCESS && recordedRows <= 0L) {
            failImmediately(
                    "SmallBank transaction " + txnName + " succeeded without positive affected rows (recordedRows="
                            + recordedRows + ")",
                    null);
            return true;
        }
        long effectiveRows = (outcome == TransactionStatus.SUCCESS)
                ? (recordedRows >= 0L ? recordedRows : 0L)
                : 0L;

        if (preState == State.WARMUP) {
            long targetWarmup = getWarmupTxns();
            long midTarget = Math.max(1L, targetWarmup / 2L);
            if (warmupStartNs < 0L) {
                warmupStartNs = nowNs;
            }
            if (outcome == TransactionStatus.SUCCESS) {
                warmupOk++;
            } else {
                warmupUserAborts++;
            }
            totalCompletedForSampling++;
            long completed = warmupOk + warmupUserAborts;
            if (completed == midTarget) {
                warmupMidNs = nowNs;
            }
            if (completed >= targetWarmup) {
                warmupEndNs = nowNs;
                if (warmupMidNs < 0L) {
                    warmupMidNs = warmupEndNs;
                }
                handleWarmupComplete(conn, targetWarmup);
            } else if ((totalCompletedForSampling % getMemSampleStride()) == 0L) {
                sampleSystemResources("WARMUP", totalCompletedForSampling);
            }
            return false;
        }

        if (preState == State.MEASURE) {
            long targetRoi = getRoiTxns();
            long beforeCompleted = measureOk + measureUserAborts;
            long midTarget = targetRoi / 2L;
            boolean isOk = (outcome == TransactionStatus.SUCCESS);

            if (isOk) {
                measureOk++;
            } else {
                measureUserAborts++;
            }
            totalCompletedForSampling++;

            TxnCounter tc = txnStats.computeIfAbsent(txnName, k -> new TxnCounter());
            tc.record(isOk, effectiveRows);

            if (beforeCompleted < midTarget) {
                firstHalf.record(txnName, isOk, effectiveRows, nowNs);
            } else {
                secondHalf.record(txnName, isOk, effectiveRows, nowNs);
            }

            long completed = measureOk + measureUserAborts;
            if (completed >= targetRoi) {
                handleRoiComplete(conn, targetRoi);
                return true;
            } else if ((totalCompletedForSampling % getMemSampleStride()) == 0L) {
                sampleSystemResources("MEASURE", totalCompletedForSampling);
            }
            return false;
        }

        return false;
    }

    private static void handleWarmupComplete(Connection conn, long targetWarmup) {
        assertNoLocksHeld();
        if (!warmupCompletedFlag.compareAndSet(false, true)) {
            return;
        }

        long failed = failedRequests.get();
        if (failed != 0L || (warmupOk + warmupUserAborts) != targetWarmup) {
            failImmediately(
                    "Warmup invariants failed: warmup_ok=" + warmupOk
                            + " warmup_user_aborts=" + warmupUserAborts
                            + " target=" + targetWarmup + " failed=" + failed,
                    null);
            return;
        }
        if (!"SMALLBANK".equals(getCaseName()) && warmupUserAborts != 0L) {
            failImmediately("Warmup user_aborts must be 0 for " + getCaseName(), null);
            return;
        }

        long[] pgStats = queryPgStatDatabase(conn);
        warmupEndPgBlksHit = pgStats[0];
        warmupEndPgBlksRead = pgStats[1];
        double hitRatio = computeRatio(warmupEndPgBlksHit, warmupEndPgBlksHit + warmupEndPgBlksRead);

        long[] gcStats = readGcStats();
        sampleSystemResources("post_warmup", warmupOk + warmupUserAborts);
        emitMemCheck("post_warmup");

        long firstHalfMs = Math.max(0L, (warmupMidNs - warmupStartNs) / 1_000_000L);
        long secondHalfMs = Math.max(0L, (warmupEndNs - warmupMidNs) / 1_000_000L);

        StringBuilder sb = new StringBuilder(640);
        sb.append("PG_").append(getCaseName()).append("_WARMUP_DONE {");
        appendJsonString(sb, "workload", getWorkloadId()).append(',');
        appendJsonString(sb, "case", getCaseName()).append(',');
        appendJsonLong(sb, "warmup_txns", targetWarmup).append(',');
        appendJsonLong(sb, "warmup_ok", warmupOk).append(',');
        appendJsonLong(sb, "warmup_user_aborts", warmupUserAborts).append(',');
        appendJsonLong(sb, "failed_requests", failed).append(',');
        appendJsonLong(sb, "internal_retries", warmupInternalRetries.get()).append(',');
        appendJsonLong(sb, "pg_blks_hit", warmupEndPgBlksHit).append(',');
        appendJsonLong(sb, "pg_blks_read", warmupEndPgBlksRead).append(',');
        appendJsonDouble(sb, "pg_cache_hit_ratio", hitRatio).append(',');
        appendJsonLong(sb, "gc_count", gcStats[0]).append(',');
        appendJsonLong(sb, "gc_time_ms", gcStats[1]).append(',');
        appendJsonLong(sb, "mem_available_kib", lastMemAvailableKib).append(',');
        appendJsonLong(sb, "min_mem_available_kib", effectiveMinMemKib()).append(',');
        appendJsonPct(sb, "work_used_pct", lastWorkUsedPct).append(',');
        appendJsonPct(sb, "max_work_used_pct", maxWorkUsedPct).append(',');
        appendJsonLong(sb, "pgdata_wal_kib", lastPgdataWalKib).append(',');
        appendJsonLong(sb, "max_pgdata_wal_kib", maxPgdataWalKib).append(',');
        appendJsonLong(sb, "warmup_first_half_ms", firstHalfMs).append(',');
        appendJsonLong(sb, "warmup_second_half_ms", secondHalfMs);
        sb.append('}');

        writeConsoleLine(sb.toString());

        // Invoke NEMU start-ROI trap strictly WITHOUT --cushion-25m and WITHOUT holding any lock.
        if (isProfiling()) {
            int rc = invokeTrap("0x101");
            if (rc != 0) {
                failImmediately("nemu-trap 0x101 exited with rc=" + rc, null);
                return;
            }
        } else {
            writeConsoleLine("PG_" + getCaseName() + "_PROFILING_SKIPPED workload=" + getWorkloadId());
        }

        measureStartNs = System.nanoTime();
        BenchmarkState ts = testStateRef;
        if (ts != null) {
            synchronized (ts) {
                ts.startMeasure();
            }
        }
    }

    private static void handleRoiComplete(Connection conn, long targetRoi) {
        assertNoLocksHeld();
        if (!roiCompletedFlag.compareAndSet(false, true)) {
            return;
        }

        long failed = failedRequests.get();
        String caseName = getCaseName();

        // Mandatory pre-exit invariant checks before any sort/JSON/stop_db.
        if ((measureOk + measureUserAborts) != targetRoi) {
            failImmediately(
                    "ROI count mismatch: measure_ok=" + measureOk
                            + " measure_user_aborts=" + measureUserAborts
                            + " roi_txns=" + targetRoi,
                    null);
            return;
        }
        if (failed != 0L) {
            failImmediately("ROI failed_requests must be 0, got " + failed, null);
            return;
        }
        if (measureOk <= 0L) {
            failImmediately("ROI measure_ok must be > 0, got " + measureOk, null);
            return;
        }
        if ("SMALLBANK".equals(caseName)) {
            if (measureUserAborts * 20L > measureOk) {
                failImmediately(
                        "SmallBank abort ratio exceeded: measure_user_aborts=" + measureUserAborts
                                + " measure_ok=" + measureOk,
                        null);
                return;
            }
        } else if (measureUserAborts != 0L) {
            failImmediately(
                    "Non-SmallBank case " + caseName + " disallowed measure_user_aborts=" + measureUserAborts,
                    null);
            return;
        }

        long[] pgStats = queryPgStatDatabase(conn);
        long deltaHit = pgStats[0] - warmupEndPgBlksHit;
        long deltaRead = pgStats[1] - warmupEndPgBlksRead;
        long reportHit = (deltaHit >= 0L && deltaRead >= 0L && (deltaHit + deltaRead) > 0L) ? deltaHit : pgStats[0];
        long reportRead = (deltaHit >= 0L && deltaRead >= 0L && (deltaHit + deltaRead) > 0L) ? deltaRead : pgStats[1];
        double hitRatio = computeRatio(reportHit, reportHit + reportRead);

        long[] gcStats = readGcStats();
        sampleSystemResources("pre_exit", measureOk + measureUserAborts);
        emitMemCheck("pre_exit");

        long minMem = effectiveMinMemKib();
        StringBuilder sb = new StringBuilder(2048);
        sb.append("PG_").append(caseName).append("_ROI_SUMMARY {");
        appendJsonString(sb, "workload", getWorkloadId()).append(',');
        appendJsonString(sb, "case", caseName).append(',');
        appendJsonLong(sb, "roi_txns", targetRoi).append(',');
        appendJsonLong(sb, "measure_ok", measureOk).append(',');
        appendJsonLong(sb, "measure_user_aborts", measureUserAborts).append(',');
        appendJsonLong(sb, "failed_requests", failed).append(',');
        appendJsonLong(sb, "internal_retries", measureInternalRetries.get()).append(',');
        appendJsonLong(sb, "pg_blks_hit", reportHit).append(',');
        appendJsonLong(sb, "pg_blks_read", reportRead).append(',');
        appendJsonDouble(sb, "pg_cache_hit_ratio", hitRatio).append(',');
        appendJsonLong(sb, "gc_count", gcStats[0]).append(',');
        appendJsonLong(sb, "gc_time_ms", gcStats[1]).append(',');
        appendJsonLong(sb, "mem_available_kib", lastMemAvailableKib).append(',');
        appendJsonLong(sb, "min_mem_available_kib", minMem).append(',');
        appendJsonPct(sb, "work_used_pct", lastWorkUsedPct).append(',');
        appendJsonPct(sb, "max_work_used_pct", maxWorkUsedPct).append(',');
        appendJsonLong(sb, "pgdata_wal_kib", lastPgdataWalKib).append(',');
        appendJsonLong(sb, "max_pgdata_wal_kib", maxPgdataWalKib).append(',');
        sb.append("\"half_stats\":{");
        sb.append("\"first_half\":");
        appendHalfJson(sb, firstHalf);
        sb.append(",\"second_half\":");
        appendHalfJson(sb, secondHalf);
        sb.append("},\"txn_stats\":");
        appendTxnMapJson(sb, txnStats);
        sb.append('}');

        writeConsoleLine(sb.toString());

        if (minMem < MIN_MEM_AVAILABLE_KIB) {
            failImmediately(
                    "Runtime minimum MemAvailable below 4 GiB floor: min_mem_available_kib="
                            + minMem + " < " + MIN_MEM_AVAILABLE_KIB,
                    null);
            return;
        }

        // Invoke NEMU good-exit trap 0x0 immediately before Collections.sort/JSON/stop_db.
        int rc = invokeTrap("0x0");
        if (isTrapMustHalt()) {
            failImmediately("nemu-trap 0x0 unexpectedly returned rc=" + rc, null);
            return;
        }
        if (rc != 0) {
            failImmediately("Mock nemu-trap 0x0 returned non-zero rc=" + rc, null);
            return;
        }
        BenchmarkState ts = testStateRef;
        if (ts != null) {
            synchronized (ts) {
                ts.startCoolDown();
            }
        }
        notifyMonitor();
    }

    /**
     * Immediately count failure, print full exception & stacktrace directly to /dev/console,
     * and invoke /usr/bin/nemu-trap 0x1 strictly outside any monitor lock.
     */
    public static void failImmediately(String reason, Throwable ex) {
        assertNoLocksHeld();
        failedRequests.incrementAndGet();
        boolean first = failedOnce.compareAndSet(false, true);

        StringBuilder msg = new StringBuilder(512);
        msg.append("PG_").append(getCaseName()).append("_FATAL ")
                .append("workload=").append(getWorkloadId())
                .append(" failed_requests=").append(failedRequests.get())
                .append(" reason=").append(reason);
        if (ex != null) {
            StringWriter sw = new StringWriter();
            ex.printStackTrace(new PrintWriter(sw));
            msg.append('\n').append(sw);
        }
        writeConsoleLine(msg.toString());

        BenchmarkState ts = testStateRef;
        if (ts != null) {
            synchronized (ts) {
                ts.signalError();
            }
        }
        notifyMonitor();

        if (first) {
            try {
                invokeTrap("0x1");
            } catch (RuntimeException trapEx) {
                writeConsoleLine("PG_" + getCaseName() + "_TRAP_ERROR " + trapEx.getMessage());
            }
            if (isTrapMustHalt()) {
                Runtime.getRuntime().halt(1);
            }
        }
        throw new FactoryAbortError("0x1", reason, ex);
    }

    private static void assertNoLocksHeld() {
        BenchmarkState ts = testStateRef;
        if (ts != null && Thread.holdsLock(ts)) {
            throw new IllegalStateException("BUG: testState monitor lock must not be held during trap/IO");
        }
        if (Thread.holdsLock(FactoryPgBenchBase.class)) {
            throw new IllegalStateException("BUG: FactoryPgBenchBase monitor lock must not be held during trap/IO");
        }
    }

    private static int invokeTrap(String hexCode) {
        assertNoLocksHeld();
        String trapBin = System.getProperty("ss.pg.trap_bin", "/usr/bin/nemu-trap");
        try {
            ProcessBuilder pb = new ProcessBuilder(trapBin, hexCode);
            pb.inheritIO();
            return pb.start().waitFor();
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new IllegalStateException("Trap " + hexCode + " interrupted", e);
        } catch (IOException e) {
            throw new IllegalStateException("Trap " + hexCode + " failed to launch " + trapBin, e);
        }
    }

    private static long[] queryPgStatDatabase(Connection conn) {
        if (conn == null) {
            if (isCountMode()) {
                failImmediately("Null JDBC Connection during queryPgStatDatabase()", null);
            }
            return new long[]{0L, 0L};
        }
        try {
            // Ensure PG 17 backend stats are flushed to shared memory and snapshot cleared.
            try (Statement st = conn.createStatement()) {
                st.execute("SELECT pg_stat_force_next_flush()");
            }
            if (!conn.getAutoCommit()) {
                conn.commit();
            }
            try (Statement st = conn.createStatement()) {
                st.execute("SELECT pg_stat_clear_snapshot()");
            }
            long blksHit;
            long blksRead;
            try (Statement st = conn.createStatement();
                 ResultSet rs = st.executeQuery(
                         "SELECT blks_hit, blks_read FROM pg_stat_database WHERE datname = current_database()")) {
                if (!rs.next()) {
                    throw new SQLException("pg_stat_database returned 0 rows for current_database()");
                }
                blksHit = rs.getLong(1);
                blksRead = rs.getLong(2);
            }
            if (blksHit < 0L || blksRead < 0L) {
                throw new SQLException(
                        "Invalid negative pg_stat_database counts: blks_hit=" + blksHit + " blks_read=" + blksRead);
            }
            if (!conn.getAutoCommit()) {
                conn.commit();
            }
            return new long[]{blksHit, blksRead};
        } catch (SQLException | RuntimeException ex) {
            try {
                if (!conn.getAutoCommit()) {
                    conn.rollback();
                }
            } catch (SQLException rbEx) {
                ex.addSuppressed(rbEx);
            }
            if (isCountMode()) {
                failImmediately("queryPgStatDatabase failed: " + ex.getMessage(), ex);
            }
            writeConsoleLine("PG_" + getCaseName() + "_STAT_WARN " + ex.getMessage());
            return new long[]{0L, 0L};
        }
    }

    private static long[] readGcStats() {
        long count = 0L;
        long timeMs = 0L;
        for (GarbageCollectorMXBean bean : ManagementFactory.getGarbageCollectorMXBeans()) {
            long c = bean.getCollectionCount();
            if (c > 0L) {
                count += c;
            }
            long t = bean.getCollectionTime();
            if (t > 0L) {
                timeMs += t;
            }
        }
        return new long[]{count, timeMs};
    }

    public static long readMemAvailableKib() {
        String meminfoPath = System.getProperty("ss.pg.meminfo_path", "/proc/meminfo");
        try (BufferedReader br = new BufferedReader(new FileReader(meminfoPath, StandardCharsets.UTF_8))) {
            String line;
            while ((line = br.readLine()) != null) {
                if (line.startsWith("MemAvailable:")) {
                    String[] parts = line.trim().split("\\s+");
                    if (parts.length >= 2) {
                        return Long.parseLong(parts[1]);
                    }
                }
            }
        } catch (IOException | NumberFormatException ignored) {
        }
        return -1L;
    }

    private static long dirSizeKib(File dir) {
        if (dir == null || !dir.exists()) {
            return 0L;
        }
        long bytes = dirSizeBytes(dir);
        return (bytes + 1023L) / 1024L;
    }

    private static long dirSizeBytes(File node) {
        if (node == null || !node.exists() || Files.isSymbolicLink(node.toPath())) {
            return 0L;
        }
        if (node.isFile()) {
            return Math.max(0L, node.length());
        }
        File[] children = node.listFiles();
        if (children == null) {
            return 0L;
        }
        long sum = 0L;
        for (File c : children) {
            sum += dirSizeBytes(c);
        }
        return sum;
    }

    private static long effectiveMinMemKib() {
        return (minMemAvailableKib == Long.MAX_VALUE) ? lastMemAvailableKib : minMemAvailableKib;
    }

    private static void loadShellWatermarksIfNeeded() {
        if (shellWatermarksLoaded) {
            return;
        }
        shellWatermarksLoaded = true;
        String wmPath = System.getProperty("ss.pg.mem_watermark_file", "");
        if (wmPath == null || wmPath.isEmpty()) {
            return;
        }
        File wmFile = new File(wmPath);
        if (!wmFile.isFile()) {
            return;
        }
        try (BufferedReader br = new BufferedReader(new FileReader(wmFile, StandardCharsets.UTF_8))) {
            String line;
            while ((line = br.readLine()) != null) {
                int eq = line.indexOf('=');
                if (eq <= 0) {
                    continue;
                }
                String k = line.substring(0, eq).trim();
                String v = line.substring(eq + 1).trim();
                if (v.isEmpty()) {
                    continue;
                }
                if ("MIN_MEM_AVAILABLE_KIB_SEEN".equals(k)) {
                    long parsed = Long.parseLong(v);
                    if (parsed >= 0L && parsed < minMemAvailableKib) {
                        minMemAvailableKib = parsed;
                    }
                } else if ("MAX_WORK_USED_PCT_SEEN".equals(k)) {
                    double parsed = Double.parseDouble(v);
                    if (Double.isFinite(parsed) && parsed >= 0.0 && parsed <= 100.0 && parsed > maxWorkUsedPct) {
                        maxWorkUsedPct = parsed;
                    }
                } else if ("MAX_PGDATA_WAL_KIB_SEEN".equals(k)) {
                    long parsed = Long.parseLong(v);
                    if (parsed >= 0L && parsed > maxPgdataWalKib) {
                        maxPgdataWalKib = parsed;
                    }
                }
            }
        } catch (IOException | NumberFormatException ignored) {
            // Keep clean in-JVM watermarks if shell handoff file is unreadable.
        }
    }

    private static void sampleSystemResources(String phaseLabel, long completedCount) {
        loadShellWatermarksIfNeeded();
        long memAvailKib = readMemAvailableKib();
        if (memAvailKib < 0L) {
            if (isCountMode()) {
                failImmediately(
                        "Failed to read MemAvailable from "
                                + System.getProperty("ss.pg.meminfo_path", "/proc/meminfo"),
                        null);
                return;
            }
            memAvailKib = 0L;
        }

        String workDirPath = System.getProperty("ss.pg.work_dir", "/work");
        File workDir = new File(workDirPath);
        long totalKib = 0L;
        long usedKib = 0L;
        double usedPct = 0.0;
        if (workDir.exists()) {
            long totalBytes = Math.max(0L, workDir.getTotalSpace());
            long usableBytes = Math.max(0L, workDir.getUsableSpace());
            totalKib = totalBytes / 1024L;
            usedKib = Math.max(0L, (totalBytes - usableBytes) / 1024L);
            if (totalKib > 0L) {
                usedPct = Math.min(100.0, Math.max(0.0, (usedKib * 100.0) / (double) totalKib));
            }
        }

        File pgdataDir = new File(workDir, "pgdata");
        long pgdataWalKib = dirSizeKib(pgdataDir);
        long pgWalOnlyKib = dirSizeKib(new File(pgdataDir, "pg_wal"));

        long prevMin = minMemAvailableKib;
        lastMemAvailableKib = memAvailKib;
        lastWorkUsedKib = usedKib;
        lastWorkTotalKib = totalKib;
        lastWorkUsedPct = usedPct;
        lastPgdataWalKib = pgdataWalKib;
        lastPgWalOnlyKib = pgWalOnlyKib;

        if (memAvailKib < minMemAvailableKib) {
            minMemAvailableKib = memAvailKib;
        }
        if (usedPct > maxWorkUsedPct) {
            maxWorkUsedPct = usedPct;
        }
        if (pgdataWalKib > maxPgdataWalKib) {
            maxPgdataWalKib = pgdataWalKib;
        }

        if (memAvailKib < MIN_MEM_AVAILABLE_KIB && (!lowMemLogged || memAvailKib < prevMin)) {
            lowMemLogged = true;
            StringBuilder lowSb = new StringBuilder(256);
            lowSb.append("PG_MEM_LOW_WATERMARK {");
            appendJsonString(lowSb, "workload", getWorkloadId()).append(',');
            appendJsonString(lowSb, "phase", phaseLabel).append(',');
            appendJsonLong(lowSb, "completed_txns", completedCount).append(',');
            appendJsonLong(lowSb, "mem_available_kib", memAvailKib).append(',');
            appendJsonLong(lowSb, "min_mem_available_kib", minMemAvailableKib).append(',');
            appendJsonLong(lowSb, "required_min_kib", MIN_MEM_AVAILABLE_KIB);
            lowSb.append('}');
            writeConsoleLine(lowSb.toString());
        }
    }

    private static void emitMemCheck(String stage) {
        StringBuilder sb = new StringBuilder(384);
        sb.append("PG_MEM_CHECK {");
        appendJsonString(sb, "stage", stage).append(',');
        appendJsonString(sb, "workload", getWorkloadId()).append(',');
        appendJsonLong(sb, "mem_available_kib", lastMemAvailableKib).append(',');
        appendJsonLong(sb, "min_mem_available_kib", effectiveMinMemKib()).append(',');
        appendJsonLong(sb, "work_used_kib", lastWorkUsedKib).append(',');
        appendJsonLong(sb, "work_total_kib", lastWorkTotalKib).append(',');
        appendJsonPct(sb, "work_used_pct", lastWorkUsedPct).append(',');
        appendJsonPct(sb, "max_work_used_pct", maxWorkUsedPct).append(',');
        appendJsonLong(sb, "pgdata_wal_kib", lastPgdataWalKib).append(',');
        appendJsonLong(sb, "pg_wal_only_kib", lastPgWalOnlyKib).append(',');
        appendJsonLong(sb, "max_pgdata_wal_kib", maxPgdataWalKib);
        sb.append('}');
        writeConsoleLine(sb.toString());
    }

    private static void writeConsoleLine(String line) {
        String consolePath = System.getProperty("ss.pg.console_path", "/dev/console");
        byte[] bytes = (line + "\n").getBytes(StandardCharsets.UTF_8);
        try (FileOutputStream fos = new FileOutputStream(consolePath, true)) {
            fos.write(bytes);
            fos.flush();
            try {
                fos.getFD().sync();
            } catch (SyncFailedException ignored) {
                // Character devices like /dev/console may return EINVAL on fsync;
                // FileOutputStream.write + flush already pushed bytes directly to kernel tty.
            }
        } catch (IOException e) {
            System.out.println(line);
            System.out.flush();
        }
    }

    private static double computeRatio(long num, long denom) {
        if (denom <= 0L) {
            return 0.0;
        }
        return (double) num / (double) denom;
    }

    private static void appendHalfJson(StringBuilder sb, HalfCounter hc) {
        double emptyRatio = computeRatio(hc.emptyCount, hc.ok);
        double hitRatio = (hc.ok > 0L) ? (1.0 - emptyRatio) : 0.0;
        sb.append('{');
        appendJsonLong(sb, "txns", hc.txns).append(',');
        appendJsonLong(sb, "ok", hc.ok).append(',');
        appendJsonLong(sb, "user_aborts", hc.userAborts).append(',');
        appendJsonLong(sb, "rows_total", hc.rowsTotal).append(',');
        appendJsonLong(sb, "empty_count", hc.emptyCount).append(',');
        appendJsonDouble(sb, "hit_ratio", hitRatio).append(',');
        appendJsonDouble(sb, "empty_ratio", emptyRatio).append(',');
        appendJsonLong(sb, "elapsed_ms", hc.elapsedMs()).append(',');
        sb.append("\"by_txn\":");
        appendTxnMapJson(sb, hc.byTxn);
        sb.append('}');
    }

    private static void appendTxnMapJson(StringBuilder sb, TreeMap<String, TxnCounter> map) {
        sb.append('{');
        boolean first = true;
        for (Map.Entry<String, TxnCounter> entry : map.entrySet()) {
            if (!first) {
                sb.append(',');
            }
            first = false;
            TxnCounter tc = entry.getValue();
            long hitCount = Math.max(0L, tc.ok - tc.emptyCount);
            double emptyRatio = computeRatio(tc.emptyCount, tc.ok);
            double hitRatio = computeRatio(hitCount, tc.ok);
            sb.append('"').append(escapeJson(entry.getKey())).append("\":{");
            appendJsonLong(sb, "count", tc.count).append(',');
            appendJsonLong(sb, "ok", tc.ok).append(',');
            appendJsonLong(sb, "user_aborts", tc.userAborts).append(',');
            appendJsonLong(sb, "rows_total", tc.rowsTotal).append(',');
            appendJsonLong(sb, "empty_count", tc.emptyCount).append(',');
            appendJsonLong(sb, "hit_count", hitCount).append(',');
            appendJsonDouble(sb, "hit_ratio", hitRatio).append(',');
            appendJsonDouble(sb, "empty_ratio", emptyRatio);
            sb.append('}');
        }
        sb.append('}');
    }

    private static StringBuilder appendJsonString(StringBuilder sb, String key, String value) {
        return sb.append('"').append(escapeJson(key)).append("\":\"")
                .append(escapeJson(value == null ? "" : value)).append('"');
    }

    private static StringBuilder appendJsonLong(StringBuilder sb, String key, long value) {
        return sb.append('"').append(escapeJson(key)).append("\":").append(value);
    }

    private static StringBuilder appendJsonDouble(StringBuilder sb, String key, double value) {
        double safe = (Double.isNaN(value) || Double.isInfinite(value)) ? 0.0 : value;
        return sb.append('"').append(escapeJson(key)).append("\":")
                .append(String.format(Locale.ROOT, "%.4f", safe));
    }

    private static StringBuilder appendJsonPct(StringBuilder sb, String key, double value) {
        double safe = (Double.isNaN(value) || Double.isInfinite(value)) ? 0.0 : Math.min(100.0, Math.max(0.0, value));
        return sb.append('"').append(escapeJson(key)).append("\":")
                .append(String.format(Locale.ROOT, "%.2f", safe));
    }

    private static String escapeJson(String s) {
        StringBuilder out = new StringBuilder(s.length());
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            switch (c) {
                case '"' -> out.append("\\\"");
                case '\\' -> out.append("\\\\");
                case '\b' -> out.append("\\b");
                case '\f' -> out.append("\\f");
                case '\n' -> out.append("\\n");
                case '\r' -> out.append("\\r");
                case '\t' -> out.append("\\t");
                default -> {
                    if (c < 0x20) {
                        out.append(String.format(Locale.ROOT, "\\u%04x", (int) c));
                    } else {
                        out.append(c);
                    }
                }
            }
        }
        return out.toString();
    }
}
