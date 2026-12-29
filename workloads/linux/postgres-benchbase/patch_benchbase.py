#!/usr/bin/env python3
"""Patch and compile the BenchBase Java overlay for PostgreSQL count mode.

All deterministic source patches from the verified ss-pg-benchbase recipe are
ported here: fixed random seeds (Phase, distributions.Utils, BenchmarkModule),
deterministic Twitter business timestamps/trace rows, strict SmallBank
updated==1 checks, per-procedure row accounting, Worker/ThreadBench count-mode
lifecycle and failure propagation, and disabling unbounded LatencyRecord
accumulation.  The script can optionally compile the patched overlay against a
prebuilt benchbase-postgres.tgz with the host Java 21 JDK and verify classpath
precedence, or run `--self-test` offline.
"""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
from urllib.parse import urlparse

DEFAULT_RANDOM_SEED = 20261226
MAX_RANDOM_SEED = 2147483647
JAVA_SOURCE_TARGET = "17"
EXPECTED_CLASSFILE_MAJOR = 61
MAX_JDK21_CLASSFILE_MAJOR = 65
_ACTIVE_RANDOM_SEED = DEFAULT_RANDOM_SEED


def replace_once(source: str, old: str, new: str, *, label: str = "") -> str:
    count = source.count(old)
    if count != 1:
        raise ValueError(f"Expected 1 occurrence of patch context ({label}), found {count}: {old!r}")
    return source.replace(old, new, 1)


def patch_phase(src: str) -> str:
    return replace_once(
        src,
        "private final Random gen = new Random();",
        f"private final Random gen = new Random({_ACTIVE_RANDOM_SEED}L);",
        label="Phase.gen",
    )


def patch_utils(src: str) -> str:
    src = replace_once(
        src,
        "private static final Random rand = new Random();",
        f"private static final Random rand = new Random({_ACTIVE_RANDOM_SEED}L);",
        label="Utils.rand",
    )
    src = replace_once(
        src,
        "ret = new Random(rand.nextLong());",
        "synchronized (rand) { ret = new Random(rand.nextLong()); }",
        label="Utils.random.sync",
    )
    return src


def patch_benchmark_module(src: str) -> str:
    return replace_once(
        src,
        "            } else {\n                ret = new Random();\n            }",
        f"            }} else {{\n                ret = new Random({_ACTIVE_RANDOM_SEED}L);\n            }}",
        label="BenchmarkModule.rng.fallback",
    )


def patch_insert_tweet(src: str) -> str:
    src = replace_once(
        src,
        "public class InsertTweet extends Procedure {",
        "public class InsertTweet extends Procedure {\n"
        "    public static final long BASE_EPOCH_MS = 1798243200000L; // 2026-12-26T00:00:00Z\n"
        "    private static final java.util.concurrent.atomic.AtomicLong INSERT_SEQ = "
        "new java.util.concurrent.atomic.AtomicLong(0L);",
        label="InsertTweet.fields",
    )
    src = replace_once(
        src,
        "            stmt.setDate(3, new java.sql.Date(System.currentTimeMillis()));\n"
        "            return (stmt.execute());",
        "            long seq = INSERT_SEQ.getAndIncrement();\n"
        "            stmt.setTimestamp(3, new java.sql.Timestamp(BASE_EPOCH_MS + seq * 1000L));\n"
        "            boolean isRs = stmt.execute();\n"
        "            int rows = isRs ? 0 : Math.max(0, stmt.getUpdateCount());\n"
        "            com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"InsertTweet\", rows);\n"
        "            return isRs;",
        label="InsertTweet.deterministicTimestamp",
    )
    return src


def patch_twitter_worker(src: str) -> str:
    return replace_once(
        src,
        "Time time = new Time(System.currentTimeMillis());",
        "Time time = new Time(InsertTweet.BASE_EPOCH_MS);",
        label="TwitterWorker.time",
    )


def patch_twitter_get_tweet(src: str) -> str:
    return replace_once(
        src,
        "            try (ResultSet rs = stmt.executeQuery()) {\n            }",
        "            try (ResultSet rs = stmt.executeQuery()) {\n"
        "                int rows = 0;\n"
        "                while (rs.next()) { rows++; }\n"
        "                com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"GetTweet\", rows);\n"
        "            }",
        label="GetTweet.rows",
    )


def patch_twitter_get_user_tweets(src: str) -> str:
    return replace_once(
        src,
        "            try (ResultSet rs = stmt.executeQuery()) {\n            }",
        "            try (ResultSet rs = stmt.executeQuery()) {\n"
        "                int rows = 0;\n"
        "                while (rs.next()) { rows++; }\n"
        "                com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"GetUserTweets\", rows);\n"
        "            }",
        label="GetUserTweets.rows",
    )


def patch_twitter_get_followers(src: str) -> str:
    return replace_once(
        src,
        "                    if (ctr > 0) {\n"
        "                        while (ctr++ < TwitterConstants.LIMIT_FOLLOWERS) {\n"
        "                            getFollowerNamesstmt.setLong(ctr, last);\n"
        "                        }\n"
        "                        try (ResultSet getFollowerNamesrs = getFollowerNamesstmt.executeQuery()) {\n"
        "                        }\n"
        "                    }",
        "                    int rows = 0;\n"
        "                    if (ctr > 0) {\n"
        "                        while (ctr++ < TwitterConstants.LIMIT_FOLLOWERS) {\n"
        "                            getFollowerNamesstmt.setLong(ctr, last);\n"
        "                        }\n"
        "                        try (ResultSet getFollowerNamesrs = getFollowerNamesstmt.executeQuery()) {\n"
        "                            while (getFollowerNamesrs.next()) { rows++; }\n"
        "                        }\n"
        "                    }\n"
        "                    com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"GetFollowers\", rows);",
        label="GetFollowers.rows",
    )


def patch_twitter_get_tweets_from_following(src: str) -> str:
    return replace_once(
        src,
        "                    if (ctr > 0) {\n"
        "                        while (ctr++ < TwitterConstants.LIMIT_FOLLOWERS) {\n"
        "                            stmt.setLong(ctr, last);\n"
        "                        }\n"
        "                        try (ResultSet getTweetsResult = stmt.executeQuery()) {\n"
        "                        }\n"
        "                    } else {\n"
        "                        // LOG.debug(\"No followers for user: \"+uid); // so what .. ?\n"
        "                    }",
        "                    int rows = 0;\n"
        "                    if (ctr > 0) {\n"
        "                        while (ctr++ < TwitterConstants.LIMIT_FOLLOWERS) {\n"
        "                            stmt.setLong(ctr, last);\n"
        "                        }\n"
        "                        try (ResultSet getTweetsResult = stmt.executeQuery()) {\n"
        "                            while (getTweetsResult.next()) { rows++; }\n"
        "                        }\n"
        "                    }\n"
        "                    com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"GetTweetsFromFollowing\", rows);",
        label="GetTweetsFromFollowing.rows",
    )


def patch_sibench_min_record(src: str) -> str:
    return replace_once(
        src,
        "        int minId = 0;\n"
        "        try (PreparedStatement stmt = this.getPreparedStatement(conn, minStmt); ResultSet r = stmt.executeQuery()) {\n"
        "            while (r.next()) {\n"
        "                minId = r.getInt(1);\n"
        "            }\n"
        "        }",
        "        int minId = 0;\n"
        "        int rows = 0;\n"
        "        try (PreparedStatement stmt = this.getPreparedStatement(conn, minStmt); ResultSet r = stmt.executeQuery()) {\n"
        "            while (r.next()) {\n"
        "                minId = r.getInt(1);\n"
        "                rows++;\n"
        "            }\n"
        "        }\n"
        "        com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"MinRecord\", rows);",
        label="SIBench.MinRecord.rows",
    )


def patch_sibench_update_record(src: str) -> str:
    return replace_once(
        src,
        "            stmt.executeUpdate();",
        "            int updated = stmt.executeUpdate();\n"
        "            com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"UpdateRecord\", updated);",
        label="SIBench.UpdateRecord.rows",
    )


def patch_ycsb_read_record(src: str) -> str:
    return replace_once(
        src,
        "            try (ResultSet r = stmt.executeQuery()) {\n"
        "                while (r.next()) {\n"
        "                    for (int i = 0; i < YCSBConstants.NUM_FIELDS; i++) {\n"
        "                        results[i] = r.getString(i + 1);\n"
        "                    }\n"
        "                }\n"
        "            }",
        "            int rows = 0;\n"
        "            try (ResultSet r = stmt.executeQuery()) {\n"
        "                while (r.next()) {\n"
        "                    rows++;\n"
        "                    for (int i = 0; i < YCSBConstants.NUM_FIELDS; i++) {\n"
        "                        results[i] = r.getString(i + 1);\n"
        "                    }\n"
        "                }\n"
        "            }\n"
        "            com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"ReadRecord\", rows);",
        label="YCSB.ReadRecord.rows",
    )


def patch_ycsb_scan_record(src: str) -> str:
    return replace_once(
        src,
        "                    results.add(data);\n"
        "                }\n"
        "            }",
        "                    results.add(data);\n"
        "                }\n"
        "            }\n"
        "            com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"ScanRecord\", results.size());",
        label="YCSB.ScanRecord.rows",
    )


def patch_ycsb_update_record(src: str) -> str:
    return replace_once(
        src,
        "            stmt.executeUpdate();",
        "            int updated = stmt.executeUpdate();\n"
        "            com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"UpdateRecord\", updated);",
        label="YCSB.UpdateRecord.rows",
    )


def patch_ycsb_delete_record(src: str) -> str:
    return replace_once(
        src,
        "            stmt.executeUpdate();",
        "            int deleted = stmt.executeUpdate();\n"
        "            com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"DeleteRecord\", deleted);",
        label="YCSB.DeleteRecord.rows",
    )


def patch_ycsb_insert_record(src: str) -> str:
    return replace_once(
        src,
        "            stmt.executeUpdate();",
        "            int inserted = stmt.executeUpdate();\n"
        "            com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"InsertRecord\", inserted);",
        label="YCSB.InsertRecord.rows",
    )


def patch_ycsb_rmw_record(src: str) -> str:
    src = replace_once(
        src,
        "        // Fetch it!\n"
        "        try (PreparedStatement stmt = this.getPreparedStatement(conn, selectStmt)) {\n"
        "            stmt.setInt(1, keyname);\n"
        "            try (ResultSet r = stmt.executeQuery()) {\n"
        "                while (r.next()) {\n"
        "                    for (int i = 0; i < YCSBConstants.NUM_FIELDS; i++) {\n"
        "                        results[i] = r.getString(i + 1);\n"
        "                    }\n"
        "                }\n"
        "            }",
        "        int readRows = 0;\n"
        "        // Fetch it!\n"
        "        try (PreparedStatement stmt = this.getPreparedStatement(conn, selectStmt)) {\n"
        "            stmt.setInt(1, keyname);\n"
        "            try (ResultSet r = stmt.executeQuery()) {\n"
        "                while (r.next()) {\n"
        "                    readRows++;\n"
        "                    for (int i = 0; i < YCSBConstants.NUM_FIELDS; i++) {\n"
        "                        results[i] = r.getString(i + 1);\n"
        "                    }\n"
        "                }\n"
        "            }",
        label="YCSB.RMW.read",
    )
    src = replace_once(
        src,
        "            stmt.executeUpdate();",
        "            int updated = stmt.executeUpdate();\n"
        "            com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"ReadModifyWriteRecord\", Math.max(readRows, updated));",
        label="YCSB.RMW.update",
    )
    return src


def patch_smallbank_deposit_checking(src: str) -> str:
    return replace_once(
        src,
        "        // Then update their checking balance\n"
        "        try (PreparedStatement stmt1 = this.getPreparedStatement(conn, UpdateCheckingBalance, amount, custId)) {\n"
        "            int status = stmt1.executeUpdate();\n"
        "        }",
        "        // Then update their checking balance\n"
        "        try (PreparedStatement stmt1 = this.getPreparedStatement(conn, UpdateCheckingBalance, amount, custId)) {\n"
        "            int updated = stmt1.executeUpdate();\n"
        "            if (updated != 1) {\n"
        "                throw new RuntimeException(\n"
        "                        \"SmallBank missing row on update DepositChecking.UpdateCheckingBalance custId=\" + custId + \" updated=\" + updated);\n"
        "            }\n"
        "            com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"DepositChecking\", updated);\n"
        "        }",
        label="SmallBank.DepositChecking.updateCheck",
    )


def patch_smallbank_send_payment(src: str) -> str:
    return replace_once(
        src,
        "        // Debt\n"
        "        try (PreparedStatement updateStmt = this.getPreparedStatement(conn, UpdateCheckingBalance, amount * -1d, sendAcct)) {\n"
        "            updateStmt.executeUpdate();\n"
        "        }\n"
        "        // Credit\n"
        "        try (PreparedStatement updateStmt = this.getPreparedStatement(conn, UpdateCheckingBalance, amount, destAcct)) {\n"
        "            updateStmt.executeUpdate();\n"
        "        }",
        "        // Debt\n"
        "        int debtUpdated;\n"
        "        try (PreparedStatement updateStmt = this.getPreparedStatement(conn, UpdateCheckingBalance, amount * -1d, sendAcct)) {\n"
        "            debtUpdated = updateStmt.executeUpdate();\n"
        "            if (debtUpdated != 1) {\n"
        "                throw new RuntimeException(\n"
        "                        \"SmallBank missing row on update SendPayment.debt sendAcct=\" + sendAcct + \" updated=\" + debtUpdated);\n"
        "            }\n"
        "        }\n"
        "        // Credit\n"
        "        int creditUpdated;\n"
        "        try (PreparedStatement updateStmt = this.getPreparedStatement(conn, UpdateCheckingBalance, amount, destAcct)) {\n"
        "            creditUpdated = updateStmt.executeUpdate();\n"
        "            if (creditUpdated != 1) {\n"
        "                throw new RuntimeException(\n"
        "                        \"SmallBank missing row on update SendPayment.credit destAcct=\" + destAcct + \" updated=\" + creditUpdated);\n"
        "            }\n"
        "        }\n"
        "        com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"SendPayment\", debtUpdated + creditUpdated);",
        label="SmallBank.SendPayment.updateCheck",
    )


def patch_smallbank_transact_savings(src: str) -> str:
    return replace_once(
        src,
        "        // Then update their savings balance\n"
        "        try (PreparedStatement stmt = this.getPreparedStatement(conn, UpdateSavingsBalance, amount, custId)) {\n"
        "            int status = stmt.executeUpdate();\n"
        "        }",
        "        // Then update their savings balance\n"
        "        try (PreparedStatement stmt = this.getPreparedStatement(conn, UpdateSavingsBalance, amount, custId)) {\n"
        "            int updated = stmt.executeUpdate();\n"
        "            if (updated != 1) {\n"
        "                throw new RuntimeException(\n"
        "                        \"SmallBank missing row on update TransactSavings.UpdateSavingsBalance custId=\" + custId + \" updated=\" + updated);\n"
        "            }\n"
        "            com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"TransactSavings\", updated);\n"
        "        }",
        label="SmallBank.TransactSavings.updateCheck",
    )


def patch_smallbank_write_check(src: str) -> str:
    return replace_once(
        src,
        "        if (total < amount) {\n"
        "            try (PreparedStatement updateStmt = this.getPreparedStatement(conn, UpdateCheckingBalance, amount - 1, custId)) {\n"
        "                int status = updateStmt.executeUpdate();\n"
        "            }\n"
        "        } else {\n"
        "            try (PreparedStatement updateStmt = this.getPreparedStatement(conn, UpdateCheckingBalance, amount, custId)) {\n"
        "                int status = updateStmt.executeUpdate();\n"
        "            }\n"
        "        }",
        "        int updated;\n"
        "        if (total < amount) {\n"
        "            try (PreparedStatement updateStmt = this.getPreparedStatement(conn, UpdateCheckingBalance, amount - 1, custId)) {\n"
        "                updated = updateStmt.executeUpdate();\n"
        "            }\n"
        "        } else {\n"
        "            try (PreparedStatement updateStmt = this.getPreparedStatement(conn, UpdateCheckingBalance, amount, custId)) {\n"
        "                updated = updateStmt.executeUpdate();\n"
        "            }\n"
        "        }\n"
        "        if (updated != 1) {\n"
        "            throw new RuntimeException(\n"
        "                    \"SmallBank missing row on update WriteCheck.UpdateCheckingBalance custId=\" + custId + \" updated=\" + updated);\n"
        "        }\n"
        "        com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"WriteCheck\", updated);",
        label="SmallBank.WriteCheck.updateCheck",
    )


def patch_smallbank_amalgamate(src: str) -> str:
    return replace_once(
        src,
        "        // Update Balance Information\n"
        "        int status;\n"
        "        try (PreparedStatement updateStmt0 = this.getPreparedStatement(conn, ZeroCheckingBalance, custId0)) {\n"
        "            status = updateStmt0.executeUpdate();\n"
        "        }\n\n\n"
        "        try (PreparedStatement updateStmt1 = this.getPreparedStatement(conn, UpdateSavingsBalance, total, custId1)) {\n"
        "            status = updateStmt1.executeUpdate();\n"
        "        }",
        "        // Update Balance Information\n"
        "        int updated0;\n"
        "        try (PreparedStatement updateStmt0 = this.getPreparedStatement(conn, ZeroCheckingBalance, custId0)) {\n"
        "            updated0 = updateStmt0.executeUpdate();\n"
        "            if (updated0 != 1) {\n"
        "                throw new RuntimeException(\n"
        "                        \"SmallBank missing row on update Amalgamate.ZeroCheckingBalance custId0=\" + custId0 + \" updated=\" + updated0);\n"
        "            }\n"
        "        }\n\n"
        "        int updated1;\n"
        "        try (PreparedStatement updateStmt1 = this.getPreparedStatement(conn, UpdateSavingsBalance, total, custId1)) {\n"
        "            updated1 = updateStmt1.executeUpdate();\n"
        "            if (updated1 != 1) {\n"
        "                throw new RuntimeException(\n"
        "                        \"SmallBank missing row on update Amalgamate.UpdateSavingsBalance custId1=\" + custId1 + \" updated=\" + updated1);\n"
        "            }\n"
        "        }\n"
        "        com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"Amalgamate\", updated0 + updated1);",
        label="SmallBank.Amalgamate.updateCheck",
    )


def patch_smallbank_balance(src: str) -> str:
    return replace_once(
        src,
        "        return checkingBalance + savingsBalance;",
        "        com.oltpbenchmark.FactoryPgBenchBase.recordTxnRows(\"Balance\", 3L);\n"
        "        return checkingBalance + savingsBalance;",
        label="SmallBank.Balance.rows",
    )


def patch_worker(src: str) -> str:
    src = replace_once(
        src,
        "    public final int getRequests() {\n        return latencies.size();\n    }",
        "    public final int getRequests() {\n"
        "        if (FactoryPgBenchBase.isCountMode()) {\n"
        "            return (int) FactoryPgBenchBase.getMeasuredCompleted();\n"
        "        }\n"
        "        return latencies == null ? 0 : latencies.size();\n"
        "    }",
        label="Worker.getRequests",
    )
    src = replace_once(
        src,
        "    public final Iterable<LatencyRecord.Sample> getLatencyRecords() {\n        return latencies;\n    }",
        "    public final Iterable<LatencyRecord.Sample> getLatencyRecords() {\n"
        "        return latencies == null ? java.util.Collections.emptyList() : latencies;\n"
        "    }",
        label="Worker.getLatencyRecords",
    )
    src = replace_once(
        src,
        "        latencies = new LatencyRecord(workloadState.getTestStartNs());",
        "        latencies = FactoryPgBenchBase.isCountMode() ? null : new LatencyRecord(workloadState.getTestStartNs());",
        label="Worker.latencies.init",
    )
    src = replace_once(
        src,
        "                doWork(configuration.getDatabaseType(), transactionType);\n\n"
        "                long end = System.nanoTime();\n\n"
        "                // PART 4: Record results\n\n"
        "                State postState = workloadState.getGlobalState();\n\n"
        "                switch (postState) {\n"
        "                    case MEASURE:\n"
        "                        // Non-serial measurement. Only measure if the state both\n"
        "                        // before and after was MEASURE, and the phase hasn't\n"
        "                        // changed, otherwise we're recording results for a query\n"
        "                        // that either started during the warmup phase or ended\n"
        "                        // after the timer went off.\n"
        "                        Phase postPhase = workloadState.getCurrentPhase();\n\n"
        "                        if (postPhase == null) {\n"
        "                            // Need a null check on postPhase since current phase being null is used in WorkloadState\n"
        "                            // and ThreadBench as the indication that the benchmark is over. However, there's a race\n"
        "                            // condition with postState not being changed from MEASURE to DONE yet, so we entered the\n"
        "                            // switch. In this scenario, just break from the switch.\n"
        "                            break;\n"
        "                        }\n"
        "                        if (preState == MEASURE && postPhase.getId() == prePhase.getId()) {\n"
        "                            latencies.addLatency(transactionType.getId(), start, end, this.id, prePhase.getId());\n"
        "                            intervalRequests.incrementAndGet();\n"
        "                        }\n"
        "                        if (prePhase.isLatencyRun()) {\n"
        "                            workloadState.startColdQuery();\n"
        "                        }\n"
        "                        break;\n"
        "                    case COLD_QUERY:\n"
        "                        // No recording for cold runs, but next time we will since\n"
        "                        // it'll be a hot run.\n"
        "                        if (preState == State.COLD_QUERY) {\n"
        "                            workloadState.startHotQuery();\n"
        "                        }\n"
        "                        break;\n"
        "                    default:\n"
        "                        // Do nothing\n"
        "                }",
        "                TransactionStatus outcome = doWork(configuration.getDatabaseType(), transactionType);\n\n"
        "                long end = System.nanoTime();\n\n"
        "                if (FactoryPgBenchBase.isCountMode()) {\n"
        "                    boolean stopNow = FactoryPgBenchBase.onTransactionCompleted(\n"
        "                            preState, transactionType.getName(), outcome, this.conn);\n"
        "                    if (stopNow) {\n"
        "                        workloadState.finishedWork();\n"
        "                        break;\n"
        "                    }\n"
        "                } else {\n"
        "                    State postState = workloadState.getGlobalState();\n"
        "                    switch (postState) {\n"
        "                        case MEASURE:\n"
        "                            Phase postPhase = workloadState.getCurrentPhase();\n"
        "                            if (postPhase == null) {\n"
        "                                break;\n"
        "                            }\n"
        "                            if (outcome == TransactionStatus.SUCCESS && preState == MEASURE && postPhase.getId() == prePhase.getId()) {\n"
        "                                latencies.addLatency(transactionType.getId(), start, end, this.id, prePhase.getId());\n"
        "                                intervalRequests.incrementAndGet();\n"
        "                            }\n"
        "                            if (prePhase.isLatencyRun()) {\n"
        "                                workloadState.startColdQuery();\n"
        "                            }\n"
        "                            break;\n"
        "                        case COLD_QUERY:\n"
        "                            if (preState == State.COLD_QUERY) {\n"
        "                                workloadState.startHotQuery();\n"
        "                            }\n"
        "                            break;\n"
        "                        default:\n"
        "                            break;\n"
        "                    }\n"
        "                }",
        label="Worker.run.part4",
    )

    old_dowork_start = "    protected final void doWork(DatabaseType databaseType, TransactionType transactionType) {"
    old_dowork_end = "    private boolean isRetryable(SQLException ex) {"
    start_idx = src.index(old_dowork_start)
    end_idx = src.index(old_dowork_end)
    new_dowork = """    protected final TransactionStatus doWork(DatabaseType databaseType, TransactionType transactionType) {
        TransactionStatus outcome = TransactionStatus.UNKNOWN;
        boolean countMode = FactoryPgBenchBase.isCountMode();
        try {
            int retryCount = 0;
            int maxRetryCount = configuration.getMaxRetries();

            while (retryCount < maxRetryCount && this.workloadState.getGlobalState() != State.DONE) {
                TransactionStatus status = TransactionStatus.UNKNOWN;
                if (countMode) {
                    FactoryPgBenchBase.resetAttemptRows();
                }

                if (this.conn == null) {
                    try {
                        this.conn = this.benchmark.makeConnection();
                        this.conn.setAutoCommit(false);
                        this.conn.setTransactionIsolation(this.configuration.getIsolationMode());
                    } catch (SQLException ex) {
                        if (this.conn != null) {
                            try {
                                this.conn.close();
                            } catch (SQLException closeEx) {
                                ex.addSuppressed(closeEx);
                            }
                            this.conn = null;
                        }
                        if (LOG.isDebugEnabled()) {
                            LOG.debug(String.format("%s failed to open a connection...", this));
                        }
                        if (countMode) {
                            status = TransactionStatus.ERROR;
                            outcome = status;
                            FactoryPgBenchBase.failImmediately(
                                    "Connection setup failed in " + transactionType.getName(), ex);
                            break;
                        }
                        status = TransactionStatus.RETRY;
                        outcome = status;
                        retryCount++;
                        continue;
                    }
                }

                try {
                    if (LOG.isDebugEnabled()) {
                        LOG.debug(String.format("%s %s attempting...", this, transactionType));
                    }

                    status = this.executeWork(conn, transactionType);

                    if (LOG.isDebugEnabled()) {
                        LOG.debug(String.format("%s %s completed with status [%s]...", this, transactionType, status.name()));
                    }

                    if (countMode && status != TransactionStatus.SUCCESS) {
                        try {
                            if (this.conn != null) {
                                conn.rollback();
                            }
                        } catch (SQLException rbEx) {
                            FactoryPgBenchBase.failImmediately(
                                    "Rollback failed after non-SUCCESS status=" + status + " in " + transactionType.getName(),
                                    rbEx);
                        }
                        outcome = (status == null ? TransactionStatus.UNKNOWN : status);
                        FactoryPgBenchBase.failImmediately(
                                "Disallowed executeWork return status=" + status + " in " + transactionType.getName(),
                                null);
                        break;
                    }

                    try {
                        conn.commit();
                    } catch (SQLException commitEx) {
                        if (countMode && !isRetryable(commitEx)) {
                            try {
                                if (this.conn != null) {
                                    conn.rollback();
                                }
                            } catch (SQLException rbEx) {
                                commitEx.addSuppressed(rbEx);
                            }
                            status = TransactionStatus.ERROR;
                            outcome = status;
                            FactoryPgBenchBase.failImmediately(
                                    "Commit failed in " + transactionType.getName()
                                            + " sqlState=" + commitEx.getSQLState()
                                            + " errorCode=" + commitEx.getErrorCode(),
                                    commitEx);
                            break;
                        }
                        throw commitEx;
                    }
                    outcome = status;
                    break;

                } catch (UserAbortException ex) {
                    try {
                        if (this.conn != null) {
                            conn.rollback();
                        }
                    } catch (SQLException rbEx) {
                        if (countMode) {
                            FactoryPgBenchBase.failImmediately(
                                    "Rollback failed after UserAbortException in " + transactionType.getName(), rbEx);
                        }
                        throw rbEx;
                    }

                    ABORT_LOG.debug(String.format("%s Aborted", transactionType), ex);

                    if (countMode && !FactoryPgBenchBase.isAllowedUserAbort(ex)) {
                        status = TransactionStatus.ERROR;
                        outcome = status;
                        FactoryPgBenchBase.failImmediately(
                                "Disallowed UserAbortException in " + transactionType.getName() + ": " + ex.getMessage(),
                                ex);
                        break;
                    }

                    status = TransactionStatus.USER_ABORTED;
                    outcome = status;
                    break;

                } catch (SQLException ex) {
                    try {
                        if (this.conn != null) {
                            conn.rollback();
                        }
                    } catch (SQLException rbEx) {
                        if (countMode) {
                            rbEx.addSuppressed(ex);
                            status = TransactionStatus.ERROR;
                            outcome = status;
                            FactoryPgBenchBase.failImmediately(
                                    "Rollback failed after SQLException in " + transactionType.getName(), rbEx);
                            break;
                        }
                    }

                    if (isRetryable(ex)) {
                        LOG.debug(String.format("Retryable SQLException occurred during [%s]... current retry attempt [%d], max retry attempts [%d], sql state [%s], error code [%d].",
                                transactionType, retryCount, maxRetryCount, ex.getSQLState(), ex.getErrorCode()), ex);
                        status = TransactionStatus.RETRY;
                        outcome = status;
                        retryCount++;
                        if (countMode) {
                            FactoryPgBenchBase.recordInternalRetry(this.workloadState.getGlobalState());
                            if (retryCount >= maxRetryCount) {
                                FactoryPgBenchBase.failImmediately(
                                        "Retryable SQLException exhausted maxRetries=" + maxRetryCount + " in " + transactionType.getName(),
                                        ex);
                            }
                        }
                    } else {
                        LOG.warn(String.format("SQLException occurred during [%s] and will not be retried... sql state [%s], error code [%d].",
                                transactionType, ex.getSQLState(), ex.getErrorCode()), ex);
                        status = TransactionStatus.ERROR;
                        outcome = status;
                        if (countMode) {
                            FactoryPgBenchBase.failImmediately(
                                    "Non-retryable SQLException in " + transactionType.getName()
                                            + " sqlState=" + ex.getSQLState() + " errorCode=" + ex.getErrorCode(),
                                    ex);
                        }
                        break;
                    }

                } catch (Throwable ex) {
                    if (ex instanceof FactoryPgBenchBase.FactoryAbortError) {
                        throw ex;
                    }
                    status = TransactionStatus.ERROR;
                    outcome = status;
                    if (countMode) {
                        FactoryPgBenchBase.failImmediately(
                                "Unexpected throwable in " + transactionType.getName(), ex);
                    }
                    throw ex;

                } finally {
                    if (this.configuration.getNewConnectionPerTxn() && this.conn != null) {
                        try {
                            this.conn.close();
                            this.conn = null;
                        } catch (SQLException e) {
                            LOG.error("Connection couldn't be closed.", e);
                            if (countMode && !FactoryPgBenchBase.hasFailed()) {
                                FactoryPgBenchBase.failImmediately(
                                        "Connection close failed in " + transactionType.getName(), e);
                            }
                        }
                    }

                    switch (status) {
                        case UNKNOWN -> this.txnUnknown.put(transactionType);
                        case SUCCESS -> this.txnSuccess.put(transactionType);
                        case USER_ABORTED -> this.txnAbort.put(transactionType);
                        case RETRY -> this.txnRetry.put(transactionType);
                        case RETRY_DIFFERENT -> this.txtRetryDifferent.put(transactionType);
                        case ERROR -> this.txnErrors.put(transactionType);
                    }
                }
            }

            if (countMode && outcome != TransactionStatus.SUCCESS && outcome != TransactionStatus.USER_ABORTED) {
                State cur = this.workloadState.getGlobalState();
                if (cur != State.DONE && cur != State.EXIT && cur != State.ERROR) {
                    FactoryPgBenchBase.failImmediately(
                            "Invalid final status=" + outcome + " in " + transactionType.getName(), null);
                }
            }
            return outcome;
        } catch (SQLException ex) {
            if (countMode) {
                FactoryPgBenchBase.failImmediately(
                        "Unexpected SQLException in " + transactionType.getName(), ex);
            }
            String msg = String.format("Unexpected SQLException in '%s' when executing '%s' on [%s]", this, transactionType, databaseType.name());
            throw new RuntimeException(msg, ex);
        }
    }

"""
    return src[:start_idx] + new_dowork + src[end_idx:]


def patch_thread_bench(src: str) -> str:
    src = replace_once(
        src,
        "        this.createWorkerThreads();",
        "        FactoryPgBenchBase.registerTestState(this.testState);\n"
        "        if (FactoryPgBenchBase.isCountMode() && this.workers.size() != 1) {\n"
        "            FactoryPgBenchBase.failImmediately(\n"
        "                    \"Count mode requires terminals=1, got \" + this.workers.size(), null);\n"
        "        }\n"
        "        this.createWorkerThreads();",
        label="ThreadBench.registerTestState",
    )
    src = replace_once(
        src,
        "        // Main Loop\n        while (true) {",
        "        if (FactoryPgBenchBase.isCountMode()) {\n"
        "            long warmupTimeoutNs = (phase != null ? phase.getWarmupTime() : 86400L) * 1000000000L;\n"
        "            long measureTimeoutNs = (phase != null ? phase.getTime() : 86400L) * 1000000000L;\n"
        "            long warmupDeadlineNs = warmupStart + warmupTimeoutNs;\n"
        "            while (true) {\n"
        "                try {\n"
        "                    FactoryPgBenchBase.awaitSignal(1000L);\n"
        "                } catch (InterruptedException e) {\n"
        "                    Thread.currentThread().interrupt();\n"
        "                    FactoryPgBenchBase.failImmediately(\"ThreadBench monitor interrupted\", e);\n"
        "                }\n"
        "                State cState = testState.getState();\n"
        "                if (cState == State.EXIT || cState == State.DONE || FactoryPgBenchBase.isRoiFinished()) {\n"
        "                    measureEnd = System.nanoTime();\n"
        "                    break;\n"
        "                }\n"
        "                if (cState == State.ERROR) {\n"
        "                    FactoryPgBenchBase.failImmediately(\"BenchmarkState entered ERROR\", null);\n"
        "                }\n"
        "                long nowCount = System.nanoTime();\n"
        "                // In count mode, normal wall-clock phase switching is explicitly disabled;\n"
        "                // timeout only acts as a safety guard triggering ERROR exit.\n"
        "                if (cState == State.WARMUP && nowCount >= warmupDeadlineNs) {\n"
        "                    synchronized (testState) {\n"
        "                        testState.signalError();\n"
        "                    }\n"
        "                    FactoryPgBenchBase.failImmediately(\n"
        "                            \"Safety timeout exceeded in WARMUP (\" + (phase != null ? phase.getWarmupTime() : -1) + \"s)\", null);\n"
        "                }\n"
        "                if (cState == State.MEASURE) {\n"
        "                    long mStart = FactoryPgBenchBase.getMeasureStartNs();\n"
        "                    if (mStart > 0L && (nowCount - mStart) >= measureTimeoutNs) {\n"
        "                        synchronized (testState) {\n"
        "                            testState.signalError();\n"
        "                        }\n"
        "                        FactoryPgBenchBase.failImmediately(\n"
        "                                \"Safety timeout exceeded in MEASURE (\" + (phase != null ? phase.getTime() : -1) + \"s)\", null);\n"
        "                    }\n"
        "                }\n"
        "            }\n"
        "            try {\n"
        "                int requests = finalizeWorkers(this.workerThreads);\n"
        "                DistributionStatistics emptyStats = DistributionStatistics.computeStatistics(new int[0]);\n"
        "                return new Results(start_ts, Math.max(1L, measureEnd - start), requests, emptyStats, samples);\n"
        "            } catch (InterruptedException e) {\n"
        "                throw new RuntimeException(e);\n"
        "            }\n"
        "        }\n\n"
        "        // Main Loop\n        while (true) {",
        label="ThreadBench.countModeLoop",
    )
    src = replace_once(
        src,
        "            testState.signalError();\n        }\n    }",
        "            testState.signalError();\n"
        "        }\n"
        "        if (FactoryPgBenchBase.isCountMode() && !(e instanceof FactoryPgBenchBase.FactoryAbortError)) {\n"
        "            FactoryPgBenchBase.failImmediately(\"Uncaught worker exception on \" + t.getName(), e);\n"
        "        }\n"
        "    }",
        label="ThreadBench.uncaughtException",
    )
    return src


PATCH_SPECS = (
    ("com/oltpbenchmark/Phase.java", patch_phase),
    ("com/oltpbenchmark/distributions/Utils.java", patch_utils),
    ("com/oltpbenchmark/api/BenchmarkModule.java", patch_benchmark_module),
    ("com/oltpbenchmark/api/Worker.java", patch_worker),
    ("com/oltpbenchmark/ThreadBench.java", patch_thread_bench),
    ("com/oltpbenchmark/benchmarks/smallbank/procedures/DepositChecking.java", patch_smallbank_deposit_checking),
    ("com/oltpbenchmark/benchmarks/smallbank/procedures/SendPayment.java", patch_smallbank_send_payment),
    ("com/oltpbenchmark/benchmarks/smallbank/procedures/TransactSavings.java", patch_smallbank_transact_savings),
    ("com/oltpbenchmark/benchmarks/smallbank/procedures/WriteCheck.java", patch_smallbank_write_check),
    ("com/oltpbenchmark/benchmarks/smallbank/procedures/Amalgamate.java", patch_smallbank_amalgamate),
    ("com/oltpbenchmark/benchmarks/smallbank/procedures/Balance.java", patch_smallbank_balance),
    ("com/oltpbenchmark/benchmarks/twitter/TwitterWorker.java", patch_twitter_worker),
    ("com/oltpbenchmark/benchmarks/twitter/procedures/InsertTweet.java", patch_insert_tweet),
    ("com/oltpbenchmark/benchmarks/twitter/procedures/GetTweet.java", patch_twitter_get_tweet),
    ("com/oltpbenchmark/benchmarks/twitter/procedures/GetUserTweets.java", patch_twitter_get_user_tweets),
    ("com/oltpbenchmark/benchmarks/twitter/procedures/GetFollowers.java", patch_twitter_get_followers),
    (
        "com/oltpbenchmark/benchmarks/twitter/procedures/GetTweetsFromFollowing.java",
        patch_twitter_get_tweets_from_following,
    ),
    ("com/oltpbenchmark/benchmarks/sibench/procedures/MinRecord.java", patch_sibench_min_record),
    ("com/oltpbenchmark/benchmarks/sibench/procedures/UpdateRecord.java", patch_sibench_update_record),
    ("com/oltpbenchmark/benchmarks/ycsb/procedures/ReadRecord.java", patch_ycsb_read_record),
    ("com/oltpbenchmark/benchmarks/ycsb/procedures/ScanRecord.java", patch_ycsb_scan_record),
    ("com/oltpbenchmark/benchmarks/ycsb/procedures/UpdateRecord.java", patch_ycsb_update_record),
    ("com/oltpbenchmark/benchmarks/ycsb/procedures/DeleteRecord.java", patch_ycsb_delete_record),
    ("com/oltpbenchmark/benchmarks/ycsb/procedures/InsertRecord.java", patch_ycsb_insert_record),
    ("com/oltpbenchmark/benchmarks/ycsb/procedures/ReadModifyWriteRecord.java", patch_ycsb_rmw_record),
)





def resolve_random_seed(value: str | int | None) -> int:
    if value is None or str(value) == "":
        raw = os.environ.get("POSTGRES_BENCHBASE_SEED", str(DEFAULT_RANDOM_SEED))
    else:
        raw = str(value)
    try:
        seed = int(raw, 10)
    except ValueError as exc:
        raise ValueError(
            f"random seed must be an integer in the range 0..{MAX_RANDOM_SEED}: {raw!r}"
        ) from exc
    if seed < 0 or seed > MAX_RANDOM_SEED:
        raise ValueError(
            f"random seed must be an integer in the range 0..{MAX_RANDOM_SEED}: {raw!r}"
        )
    return seed


def apply_patches(
    source_root: Path,
    output_dir: Path,
    hook_source: Path,
    random_seed: int,
) -> list[Path]:
    global _ACTIVE_RANDOM_SEED
    _ACTIVE_RANDOM_SEED = random_seed
    source_root = Path(source_root).resolve()
    java_root = source_root / "src/main/java"
    output = Path(output_dir).resolve()
    if output.exists():
        shutil.rmtree(output)
    output.mkdir(parents=True)

    sources: list[Path] = []
    for relative, patcher in PATCH_SPECS:
        upstream_path = java_root / relative
        if not upstream_path.is_file():
            raise FileNotFoundError(f"missing BenchBase source file: {upstream_path}")
        destination = output / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_text(
            patcher(upstream_path.read_text(encoding="utf-8")), encoding="utf-8"
        )
        sources.append(destination)

    hook_source = Path(hook_source).resolve()
    if not hook_source.is_file():
        raise FileNotFoundError(f"missing hook source file: {hook_source}")
    hook_destination = output / "com/oltpbenchmark/FactoryPgBenchBase.java"
    hook_destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(hook_source, hook_destination)
    sources.append(hook_destination)

    threadbench = (output / "com/oltpbenchmark/ThreadBench.java").read_text(
        encoding="utf-8"
    )
    for marker in (
        "FactoryPgBenchBase.registerTestState(this.testState);",
        "FactoryPgBenchBase.awaitSignal(1000L);",
        "FactoryPgBenchBase.isRoiFinished()",
    ):
        if marker not in threadbench:
            raise RuntimeError(f"patched ThreadBench.java missing marker: {marker}")
    worker = (output / "com/oltpbenchmark/api/Worker.java").read_text(
        encoding="utf-8"
    )
    if "latencies = FactoryPgBenchBase.isCountMode() ? null : new LatencyRecord" not in worker:
        raise RuntimeError("patched Worker.java did not disable LatencyRecord accumulation")
    return sources


def inspect_classfile_version(class_path: Path) -> tuple[int, int]:
    raw = class_path.read_bytes()
    if len(raw) < 8:
        raise ValueError(f"Truncated class file: {class_path}")
    magic, minor, major = struct.unpack(">IHH", raw[:8])
    if magic != 0xCAFEBABE:
        raise ValueError(f"Invalid class magic {magic:#x} in {class_path}")
    return major, minor


def ensure_jdk_compiler() -> None:
    try:
        proc = subprocess.run(
            ["java", "-XX:-UsePerfData", "-m", "jdk.compiler/com.sun.tools.javac.Main", "-version"],
            text=True,
            capture_output=True,
        )
    except FileNotFoundError as exc:
        raise RuntimeError("host java command not found; a Java 21 JDK is required") from exc
    if proc.returncode != 0:
        raise RuntimeError(
            "a host Java 21 JDK (with jdk.compiler) is required to compile the "
            f"BenchBase overlay: {proc.stderr.strip() or proc.stdout.strip()}"
        )


def extract_kit_jars(dist_tgz: Path, dest_dir: Path) -> Path:
    dist_tgz = Path(dist_tgz).resolve()
    if not dist_tgz.is_file():
        raise FileNotFoundError(f"BenchBase distribution archive not found: {dist_tgz}")
    dest_dir.mkdir(parents=True, exist_ok=True)
    required = {"benchbase-postgres/benchbase.jar"}
    found_required: set[str] = set()
    with tarfile.open(dist_tgz, "r:gz") as archive:
        members = []
        for member in archive:
            if member.isfile() and member.name.endswith(".jar"):
                members.append(member)
                if member.name in required:
                    found_required.add(member.name)
        if found_required != required:
            raise RuntimeError(
                f"{dist_tgz} is missing required jar members: {sorted(required - found_required)}"
            )
        archive.extractall(dest_dir, members=members, filter="data")
    kit_dir = dest_dir / "benchbase-postgres"
    if not (kit_dir / "benchbase.jar").is_file():
        raise RuntimeError(f"failed to extract benchbase.jar from {dist_tgz}")
    if not sorted((kit_dir / "lib").glob("*.jar")):
        raise RuntimeError(f"{dist_tgz} does not contain benchbase-postgres/lib/*.jar")
    return kit_dir


def verify_classpath_precedence(classes_dir: Path, kit_dir: Path) -> dict[str, str]:
    """Verify via live OpenJDK classloader that classes_dir wins over benchbase.jar."""
    probe_classes = [
        "com.oltpbenchmark.FactoryPgBenchBase",
        *[
            relative[:-5].replace("/", ".")
            for relative, _ in PATCH_SPECS
        ],
    ]
    cp = f"{classes_dir}:{kit_dir / 'benchbase.jar'}:{kit_dir / 'lib'}/*"
    java_probe = r"""
import java.net.URL;
public class _CpProbe {
    public static void main(String[] args) throws Exception {
        for (String clsName : args) {
            Class<?> c = Class.forName(clsName, false, _CpProbe.class.getClassLoader());
            URL loc = c.getProtectionDomain().getCodeSource().getLocation();
            System.out.println(clsName + " => " + loc);
        }
    }
}
"""
    resolved: dict[str, str] = {}
    with tempfile.TemporaryDirectory(prefix="pg_benchbase_cp_probe_") as td:
        td_path = Path(td)
        probe_src = td_path / "_CpProbe.java"
        probe_src.write_text(java_probe, encoding="utf-8")
        compile_proc = subprocess.run(
            [
                "java",
                "-XX:-UsePerfData",
                f"-Djava.io.tmpdir={td_path}",
                "-m",
                "jdk.compiler/com.sun.tools.javac.Main",
                "-proc:none",
                "-nowarn",
                "-source",
                JAVA_SOURCE_TARGET,
                "-target",
                JAVA_SOURCE_TARGET,
                "-d",
                str(td_path),
                str(probe_src),
            ],
            text=True,
            capture_output=True,
        )
        if compile_proc.returncode != 0:
            raise RuntimeError(
                "failed to compile classpath probe:\n" + compile_proc.stderr[-2000:]
            )
        proc = subprocess.run(
            ["java", "-XX:-UsePerfData", "-cp", f"{td_path}:{cp}", "_CpProbe", *probe_classes],
            text=True,
            capture_output=True,
        )
        if proc.returncode != 0:
            raise RuntimeError(
                "classpath precedence probe failed:\n" + proc.stderr[-2000:]
            )
        expected_dir = classes_dir.resolve()
        for line in proc.stdout.strip().splitlines():
            if " => " not in line:
                raise RuntimeError(f"malformed classpath probe line: {line!r}")
            cls_name, loc = line.split(" => ", 1)
            parsed = urlparse(loc.strip())
            if parsed.scheme != "file" or Path(parsed.path).resolve() != expected_dir:
                raise RuntimeError(
                    f"Classpath precedence violation for {cls_name}: loaded from "
                    f"{loc.strip()}, expected {expected_dir}"
                )
            resolved[cls_name] = str(Path(parsed.path).resolve())
        if len(resolved) != len(probe_classes):
            raise RuntimeError(
                f"classpath probe returned {len(resolved)} entries, expected {len(probe_classes)}"
            )
    return resolved


def compile_overlay(
    sources: list[Path],
    classes_dir: Path,
    dist_tgz: Path,
    *,
    verify_precedence: bool = True,
) -> tuple[dict[str, str], dict[str, str]]:
    ensure_jdk_compiler()
    classes_dir = Path(classes_dir).resolve()
    if classes_dir.exists():
        shutil.rmtree(classes_dir)
    classes_dir.mkdir(parents=True)

    with tempfile.TemporaryDirectory(prefix="pg_benchbase_jars_") as jar_tmp:
        jar_tmp_path = Path(jar_tmp)
        kit_dir = extract_kit_jars(dist_tgz, jar_tmp_path)
        lib_jars = sorted((kit_dir / "lib").glob("*.jar"))
        classpath = ":".join(str(p) for p in [kit_dir / "benchbase.jar", *lib_jars])
        cmd = [
            "java",
            "-XX:-UsePerfData",
            f"-Djava.io.tmpdir={jar_tmp_path}",
            "-m",
            "jdk.compiler/com.sun.tools.javac.Main",
            "-source",
            JAVA_SOURCE_TARGET,
            "-target",
            JAVA_SOURCE_TARGET,
            "-proc:none",
            "-nowarn",
            "-encoding",
            "UTF-8",
            "-cp",
            classpath,
            "-d",
            str(classes_dir),
            *(str(p) for p in sources),
        ]
        proc = subprocess.run(cmd, cwd=jar_tmp_path, text=True, capture_output=True)
        if proc.returncode != 0:
            raise RuntimeError(
                f"BenchBase overlay compilation failed (rc={proc.returncode}):\n"
                f"STDOUT:\n{proc.stdout[-2000:]}\nSTDERR:\n{proc.stderr[-4000:]}"
            )

        class_versions: dict[str, str] = {}
        for cls_path in sorted(classes_dir.rglob("*.class")):
            major, minor = inspect_classfile_version(cls_path)
            if major > MAX_JDK21_CLASSFILE_MAJOR or major != EXPECTED_CLASSFILE_MAJOR:
                raise ValueError(
                    f"Unexpected classfile version {major}.{minor} for {cls_path} "
                    f"(expected {EXPECTED_CLASSFILE_MAJOR}.0 for Java {JAVA_SOURCE_TARGET})"
                )
            relative = cls_path.relative_to(classes_dir).as_posix()
            class_versions[relative] = f"{major}.{minor}"

        precedence = (
            verify_classpath_precedence(classes_dir, kit_dir)
            if verify_precedence
            else {}
        )
    return class_versions, precedence


def self_test(source_root: Path, dist_tgz: Path, *, verify_precedence: bool = True) -> None:
    for bad_seed in ("-1", "2147483648", "99999999999999999999", "not-a-number"):
        try:
            resolve_random_seed(bad_seed)
        except ValueError:
            pass
        else:
            raise ValueError(f"invalid random seed was not rejected: {bad_seed}")
    if resolve_random_seed("0") != 0 or resolve_random_seed("2147483647") != MAX_RANDOM_SEED:
        raise ValueError("random seed boundary values failed")
    with tempfile.TemporaryDirectory(prefix="pg_benchbase_self_test_") as td:
        td_path = Path(td)
        sources = apply_patches(
            source_root,
            td_path / "sources",
            Path(__file__).resolve().parent / "FactoryPgBenchBase.java",
            DEFAULT_RANDOM_SEED,
        )
        class_versions, precedence = compile_overlay(
            sources,
            td_path / "classes",
            dist_tgz,
            verify_precedence=verify_precedence,
        )
        if len(sources) != len(PATCH_SPECS) + 1:
            raise RuntimeError(f"unexpected patched source count: {len(sources)}")
        if not class_versions:
            raise RuntimeError("no compiled classes produced")
        if verify_precedence and len(precedence) != len(PATCH_SPECS) + 1:
            raise RuntimeError(f"incomplete classpath precedence coverage: {len(precedence)}")
        print(
            f"PATCH_BENCHBASE_SELF_TEST_OK sources={len(sources)} "
            f"classes={len(class_versions)} precedence={len(precedence)} "
            f"classfile_major={EXPECTED_CLASSFILE_MAJOR}"
        )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", type=Path, required=True)
    parser.add_argument("--output-dir", type=Path, default=None)
    parser.add_argument(
        "--hook-source",
        type=Path,
        default=Path(__file__).resolve().parent / "FactoryPgBenchBase.java",
    )
    parser.add_argument("--random-seed", default=None)
    parser.add_argument("--dist-tgz", type=Path, default=None)
    parser.add_argument("--classes-dir", type=Path, default=None)
    parser.add_argument("--skip-precedence-check", action="store_true")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    try:
        random_seed = resolve_random_seed(args.random_seed)
        if args.self_test:
            if args.dist_tgz is None:
                parser.error("--dist-tgz is required with --self-test")
            self_test(
                args.source_root,
                args.dist_tgz,
                verify_precedence=not args.skip_precedence_check,
            )
            return 0
        if args.output_dir is None:
            parser.error("--output-dir is required unless --self-test is used")
        sources = apply_patches(
            args.source_root, args.output_dir, args.hook_source, random_seed
        )
        if args.dist_tgz is not None:
            if args.classes_dir is None:
                parser.error("--classes-dir is required with --dist-tgz")
            class_versions, precedence = compile_overlay(
                sources,
                args.classes_dir,
                args.dist_tgz,
                verify_precedence=not args.skip_precedence_check,
            )
            print(
                f"PATCH_BENCHBASE_OK sources={len(sources)} "
                f"classes={len(class_versions)} precedence_verified={len(precedence)} "
                f"output={Path(args.output_dir).resolve()} random_seed={random_seed}"
            )
        else:
            print(
                f"PATCH_BENCHBASE_OK sources={len(sources)} "
                f"output={Path(args.output_dir).resolve()} random_seed={random_seed}"
            )
        return 0
    except (ValueError, FileNotFoundError, RuntimeError, tarfile.TarError) as exc:
        print(f"PATCH_BENCHBASE_FAILED: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
