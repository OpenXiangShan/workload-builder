package com.oltpbenchmark;

import com.oltpbenchmark.api.BenchmarkModule;
import com.oltpbenchmark.api.TransactionType;
import com.oltpbenchmark.api.Worker;
import com.oltpbenchmark.types.TransactionStatus;
import com.oltpbenchmark.util.Histogram;

import java.io.IOException;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Lightweight phase hook for the two-work BenchBase configuration:
 * work[1] warms up the JVM/JDBC pool/workload, then this hook checks that the
 * warmup completed transactions, invokes nemu-trap 257 when profiling is on,
 * and ThreadBench resets its measurement window for work[2]. At the end it
 * strictly validates measured transaction outcomes before results are written.
 */
public final class MysqlBenchbaseHook {
    private static final ConcurrentHashMap<Integer, StatusCounts> PHASE_COUNTS = new ConcurrentHashMap<>();
    private static final ConcurrentHashMap<Integer, ConcurrentHashMap<String, AtomicLong>> ABORT_TYPES =
            new ConcurrentHashMap<>();
    private static volatile int measuredPhaseId = -1;
    private static volatile long warmupSuccess = 0;
    private static final String CASE_NAME = System.getProperty("mysql.benchbase.case", "unknown");
    private static final boolean IS_SEATS = CASE_NAME.equals("seats");
    private static final boolean PROFILING =
            !"0".equals(System.getProperty("mysql.benchbase.profiling", "1"));

    private MysqlBenchbaseHook() {}

    private static final class StatusCounts {
        final AtomicLong success = new AtomicLong();
        final AtomicLong userAborted = new AtomicLong();
        final AtomicLong retry = new AtomicLong();
        final AtomicLong retryDifferent = new AtomicLong();
        final AtomicLong error = new AtomicLong();
        final AtomicLong unknown = new AtomicLong();
    }

    public static void recordMeasuredStatus(int phaseId, TransactionType transactionType, TransactionStatus status) {
        if (phaseId <= 0 || transactionType == null || status == null) {
            return;
        }
        StatusCounts counts = PHASE_COUNTS.computeIfAbsent(phaseId, ignored -> new StatusCounts());
        switch (status) {
            case SUCCESS -> counts.success.incrementAndGet();
            case USER_ABORTED -> {
                counts.userAborted.incrementAndGet();
                ABORT_TYPES.computeIfAbsent(phaseId, ignored -> new ConcurrentHashMap<>())
                        .computeIfAbsent(transactionType.getName(), ignored -> new AtomicLong())
                        .incrementAndGet();
            }
            case RETRY -> counts.retry.incrementAndGet();
            case RETRY_DIFFERENT -> counts.retryDifferent.incrementAndGet();
            case ERROR -> counts.error.incrementAndGet();
            case UNKNOWN -> counts.unknown.incrementAndGet();
        }
    }

    public static void setMeasuredPhaseId(int phaseId) {
        measuredPhaseId = phaseId;
    }

    public static long measuredSuccess() {
        StatusCounts counts = PHASE_COUNTS.get(measuredPhaseId);
        return counts == null ? 0 : counts.success.get();
    }

    public static boolean isMeasuredSample(LatencyRecord.Sample sample) {
        return sample != null && measuredPhaseId > 0 && sample.getPhaseId() == measuredPhaseId;
    }

    private static void invokeStartTrap() {
        System.out.printf("MYSQL_BENCHBASE_PROFILING_START case=%s trap=257%n", CASE_NAME);
        System.out.flush();
        try {
            int status = new ProcessBuilder("/usr/bin/nemu-trap", "257")
                    .inheritIO().start().waitFor();
            if (status != 0) {
                throw new IllegalStateException("nemu-trap 257 exited with status " + status);
            }
        } catch (InterruptedException ex) {
            Thread.currentThread().interrupt();
            throw new IllegalStateException("nemu-trap 257 interrupted", ex);
        } catch (IOException ex) {
            throw new IllegalStateException("nemu-trap 257 failed", ex);
        }
    }

    private static void captureDbBaseline() {
        System.out.printf("MYSQL_BENCHBASE_DB_PRE_ROI_START case=%s%n", CASE_NAME);
        System.out.flush();
        try {
            int status = new ProcessBuilder(
                    "/mysql-benchbase/capture_db_baseline.sh", CASE_NAME)
                    .inheritIO().start().waitFor();
            if (status != 0) {
                throw new IllegalStateException(
                        "capture_db_baseline.sh exited with status " + status);
            }
        } catch (InterruptedException ex) {
            Thread.currentThread().interrupt();
            throw new IllegalStateException("capture_db_baseline.sh interrupted", ex);
        } catch (IOException ex) {
            throw new IllegalStateException("capture_db_baseline.sh failed", ex);
        }
    }

    public static void beforeMeasuredPhase(List<? extends Worker<? extends BenchmarkModule>> workers) {
        long warmupOk = 0;
        long warmupRetries = 0;
        long warmupRetryDifferent = 0;
        long warmupErrors = 0;
        long warmupUnknown = 0;
        Map<String, Long> warmupAbortTypes = new TreeMap<>();
        long warmupAborts = 0;
        for (Worker<? extends BenchmarkModule> worker : workers) {
            warmupOk += worker.getTransactionSuccessHistogram().getSampleCount();
            warmupRetries += worker.getTransactionRetryHistogram().getSampleCount();
            warmupRetryDifferent += worker.getTransactionRetryDifferentHistogram().getSampleCount();
            warmupErrors += worker.getTransactionErrorHistogram().getSampleCount();
            warmupUnknown += worker.getTransactionUnknownHistogram().getSampleCount();
            Histogram<TransactionType> abortHistogram = worker.getTransactionAbortHistogram();
            for (TransactionType type : abortHistogram.values()) {
                Integer count = abortHistogram.get(type);
                if (count != null && count > 0) {
                    warmupAbortTypes.merge(type.getName(), count.longValue(), Long::sum);
                    warmupAborts += count;
                }
            }
        }
        warmupSuccess = warmupOk;
        if (warmupOk <= 0) {
            throw new IllegalStateException("MySQL BenchBase warmup completed no successful transactions");
        }
        long warmupFailed = warmupRetries + warmupErrors + warmupUnknown
                + (IS_SEATS ? 0 : warmupRetryDifferent);
        if (warmupFailed != 0) {
            throw new IllegalStateException(
                    "MySQL BenchBase warmup encountered failed/retried transactions: " + warmupFailed
                            + " (retries=" + warmupRetries
                            + " retry_different=" + warmupRetryDifferent
                            + " errors=" + warmupErrors
                            + " unknown=" + warmupUnknown + ")");
        }
        validateUserAborts(CASE_NAME, warmupOk, warmupAborts, warmupAbortTypes);
        captureDbBaseline();
        System.out.printf("MYSQL_BENCHBASE_WARMUP_DONE case=%s warmup_ok=%d warmup_aborts=%d%n",
                CASE_NAME, warmupOk, warmupAborts);
        System.out.flush();
        if (PROFILING) {
            invokeStartTrap();
        } else {
            System.out.printf("MYSQL_BENCHBASE_PROFILING_SKIPPED case=%s%n", CASE_NAME);
            System.out.flush();
        }
    }

    private static Set<String> allowedAbortTypeNames(String caseName) {
        return switch (caseName) {
            case "tatp" -> Set.of("InsertCallForwarding", "DeleteCallForwarding", "UpdateSubscriberData");
            case "wikipedia" -> Set.of("AddWatchList");
            case "tpcc" -> Set.of("NewOrder", "Delivery");
            case "smallbank" -> Set.of("Amalgamate", "Balance", "DepositChecking", "SendPayment",
                    "TransactSavings", "WriteCheck");
            case "seats" -> Set.of("NewReservation", "UpdateCustomer", "UpdateReservation");
            default -> Set.of();
        };
    }

    private static void validateAbortTypeSet(String caseName, Map<String, Long> abortTypes, long userAborts) {
        Set<String> allowed = allowedAbortTypeNames(caseName);
        long total = 0;
        for (Map.Entry<String, Long> entry : abortTypes.entrySet()) {
            if (entry.getValue() <= 0) {
                continue;
            }
            if (!allowed.contains(entry.getKey())) {
                throw new IllegalStateException(
                        "unexpected user abort type for " + caseName + ": " + entry.getKey());
            }
            total += entry.getValue();
        }
        if (total != userAborts) {
            throw new IllegalStateException(
                    "abort-type total " + total + " differs from user aborts " + userAborts);
        }
    }

    private static void validateUserAborts(String caseName, long ok, long userAborts, Map<String, Long> abortTypes) {
        validateAbortTypeSet(caseName, abortTypes, userAborts);
        if (userAborts == 0) {
            return;
        }
        switch (caseName) {
            case "tatp", "wikipedia", "tpcc", "seats" -> { }
            case "smallbank" -> {
                if (userAborts * 20 > ok) {
                    throw new IllegalStateException(caseName + " user aborts exceed 5% of successful requests: "
                            + userAborts + "/" + ok);
                }
            }
            default -> throw new IllegalStateException(
                    "unexpected user aborts for " + caseName + ": " + userAborts);
        }
    }

    public static void checkResults(Results results, List<? extends Worker<? extends BenchmarkModule>> workers) {
        int phaseId = measuredPhaseId;
        if (phaseId <= 0) {
            throw new IllegalStateException("measured phase was never entered");
        }
        StatusCounts counts = PHASE_COUNTS.get(phaseId);
        if (counts == null) {
            throw new IllegalStateException("missing measured-phase transaction counts");
        }
        long ok = counts.success.get();
        long userAborts = counts.userAborted.get();
        long retries = counts.retry.get();
        long retryDifferent = counts.retryDifferent.get();
        long errors = counts.error.get();
        long unknown = counts.unknown.get();
        long measured = results.getMeasuredRequests();
        long elapsedNs = results.getNanoseconds();
        long statusTotal = ok + userAborts + retries + retryDifferent + errors + unknown;

        if (measured <= 0 || ok <= 0 || elapsedNs <= 0) {
            throw new IllegalStateException("invalid measured results: measured=" + measured
                    + " ok=" + ok + " elapsed_ns=" + elapsedNs);
        }
        if (statusTotal != measured) {
            throw new IllegalStateException("measured status total " + statusTotal
                    + " differs from measured requests " + measured);
        }
        if (retries != 0 || errors != 0 || unknown != 0
                || (!IS_SEATS && retryDifferent != 0)) {
            throw new IllegalStateException("non-success transaction outcomes in ROI: retries=" + retries
                    + " retry_different=" + retryDifferent + " errors=" + errors + " unknown=" + unknown);
        }
        long cumulativeRetry = (long) results.getRetry().getSampleCount();
        long cumulativeRetryDifferent = (long) results.getRetryDifferent().getSampleCount();
        long cumulativeError = (long) results.getError().getSampleCount();
        long cumulativeUnknown = (long) results.getUnknown().getSampleCount();
        long cumulativeBad = cumulativeRetry + cumulativeError + cumulativeUnknown
                + (IS_SEATS ? 0 : cumulativeRetryDifferent);
        if (cumulativeBad != 0) {
            throw new IllegalStateException("failed/retried transactions observed during run: " + cumulativeBad);
        }
        if (IS_SEATS && cumulativeRetryDifferent < retryDifferent) {
            throw new IllegalStateException("retry-different histogram " + cumulativeRetryDifferent
                    + " is smaller than measured retry-different count " + retryDifferent);
        }
        if (results.getSuccess().getSampleCount() < warmupSuccess + ok) {
            throw new IllegalStateException("success histogram is smaller than warmup plus measured successes");
        }
        Map<String, Long> cumulativeAbortTypes = new TreeMap<>();
        for (TransactionType type : results.getAbort().values()) {
            Integer count = results.getAbort().get(type);
            if (count != null && count > 0) {
                cumulativeAbortTypes.merge(type.getName(), count.longValue(), Long::sum);
            }
        }
        validateAbortTypeSet(CASE_NAME, cumulativeAbortTypes,
                results.getAbort().getSampleCount());
        Map<String, Long> abortTypes = new TreeMap<>();
        ConcurrentHashMap<String, AtomicLong> rawAborts = ABORT_TYPES.get(phaseId);
        if (rawAborts != null) {
            for (Map.Entry<String, AtomicLong> entry : rawAborts.entrySet()) {
                abortTypes.put(entry.getKey(), entry.getValue().get());
            }
        }
        validateUserAborts(CASE_NAME, ok, userAborts, abortTypes);

        StringBuilder abortText = new StringBuilder();
        for (Map.Entry<String, Long> entry : abortTypes.entrySet()) {
            if (entry.getValue() <= 0) {
                continue;
            }
            if (abortText.length() > 0) {
                abortText.append(',');
            }
            abortText.append(entry.getKey()).append(':').append(entry.getValue());
        }
        String abortTypesText = abortText.length() == 0 ? "-" : abortText.toString();
        System.out.printf(
                "MYSQL_BENCHBASE_CLIENT_COUNTS case=%s measured=%d ok=%d user_aborts=%d retries=%d"
                        + " retry_different=%d errors=%d unknown=%d warmup_ok=%d elapsed_ns=%d abort_types=%s%n",
                CASE_NAME, measured, ok, userAborts, retries, retryDifferent, errors, unknown,
                warmupSuccess, elapsedNs, abortTypesText);
        System.out.flush();
    }
}
