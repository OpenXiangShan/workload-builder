#!/usr/bin/env python3
"""Stage the patched BenchBase Java sources for the single-JVM phase hook."""

from __future__ import annotations

import argparse
from pathlib import Path
import shutil
import sys

PACKAGE_DIR = Path("com/oltpbenchmark")


def replace_once(source: str, old: str, new: str, label: str) -> str:
    if source.count(old) != 1:
        raise SystemExit(f"unexpected BenchBase source for {label}: {source.count(old)} matches")
    return source.replace(old, new, 1)


def patch_threadbench(source: str) -> str:
    source = replace_once(
        source,
        "        Phase phase = null;\n",
        "        Phase phase = null;\n        boolean warmupHookDone = false;\n",
        "ThreadBench phase declaration",
    )
    source = replace_once(
        source,
        """                resetQueues = true;

                // Fetch a new Phase
                synchronized (testState) {""",
        """                resetQueues = true;

                final boolean warmupTransition =
                        !warmupHookDone && !errorThrown && phase != null && phase.getId() == 1;
                if (warmupTransition) {
                    MysqlBenchbaseHook.beforeMeasuredPhase(workers);
                    now = System.nanoTime();
                    warmupHookDone = true;
                }

                // Fetch a new Phase
                synchronized (testState) {""",
        "ThreadBench phase transition hook",
    )
    source = replace_once(
        source,
        """                    if (phase != null) {
                        // update frequency in which we check according to
                        // wakeup
                        // speed
                        // intervalNs = (long) (1000000000. / (double)
                        // lowestRate + 0.5);
                        delta += phase.getTime() * 1000000000L;
                    }""",
        """                    if (phase != null) {
                        if (warmupTransition) {
                            start = now;
                            delta = phase.getTime() * 1000000000L;
                            MysqlBenchbaseHook.setMeasuredPhaseId(phase.getId());
                        } else {
                            delta += phase.getTime() * 1000000000L;
                        }
                    }""",
        "ThreadBench measured phase reset",
    )
    source = replace_once(
        source,
        """            int requests = finalizeWorkers(this.workerThreads);

            // Combine all the latencies together in the most disgusting way
            // possible: sorting!
            for (Worker<?> w : workers) {
                for (LatencyRecord.Sample sample : w.getLatencyRecords()) {
                    samples.add(sample);
                }
            }
            Collections.sort(samples);

            // Compute stats on all the latencies
            int[] latencies = new int[samples.size()];
            for (int i = 0; i < samples.size(); ++i) {
                latencies[i] = samples.get(i).getLatencyMicrosecond();
            }
            DistributionStatistics stats = DistributionStatistics.computeStatistics(latencies);

            Results results = new Results(start_ts, measureEnd - start, requests, stats, samples);""",
        """            finalizeWorkers(this.workerThreads);

            // Keep only samples from the second (measured) work phase.
            for (Worker<?> w : workers) {
                for (LatencyRecord.Sample sample : w.getLatencyRecords()) {
                    if (MysqlBenchbaseHook.isMeasuredSample(sample)) {
                        samples.add(sample);
                    }
                }
            }
            Collections.sort(samples);

            int[] latencies = new int[samples.size()];
            for (int i = 0; i < samples.size(); ++i) {
                latencies[i] = samples.get(i).getLatencyMicrosecond();
            }
            DistributionStatistics stats = DistributionStatistics.computeStatistics(latencies);

            int measuredRequests = samples.size();
            Results results = new Results(start_ts, measureEnd - start, measuredRequests, stats, samples);""",
        "ThreadBench measured sample filtering",
    )
    source = replace_once(
        source,
        "            return (results);\n",
        "            MysqlBenchbaseHook.checkResults(results, workers);\n            return (results);\n",
        "ThreadBench result validation",
    )
    return source


def patch_worker(source: str) -> str:
    source = replace_once(
        source,
        "    protected final void doWork(DatabaseType databaseType, TransactionType transactionType) {\n",
        "    protected final TransactionStatus doWork(DatabaseType databaseType, TransactionType transactionType) {\n"
        "        TransactionStatus finalStatus = TransactionStatus.UNKNOWN;\n",
        "Worker doWork signature",
    )
    source = replace_once(
        source,
        "                doWork(configuration.getDatabaseType(), transactionType);\n",
        "                TransactionStatus measuredStatus = doWork(configuration.getDatabaseType(), transactionType);\n",
        "Worker doWork caller",
    )
    source = replace_once(
        source,
        """                        if (preState == MEASURE && postPhase.getId() == prePhase.getId()) {
                            latencies.addLatency(transactionType.getId(), start, end, this.id, prePhase.getId());
                            intervalRequests.incrementAndGet();
                        }""",
        """                        if (preState == MEASURE && postPhase.getId() == prePhase.getId()) {
                            latencies.addLatency(transactionType.getId(), start, end, this.id, prePhase.getId());
                            MysqlBenchbaseHook.recordMeasuredStatus(prePhase.getId(), transactionType, measuredStatus);
                            intervalRequests.incrementAndGet();
                        }""",
        "Worker measured status recording",
    )
    source = replace_once(
        source,
        """                    switch (status) {
                        case UNKNOWN -> this.txnUnknown.put(transactionType);""",
        """                    finalStatus = status;
                    switch (status) {
                        case UNKNOWN -> this.txnUnknown.put(transactionType);""",
        "Worker final status capture",
    )
    source = replace_once(
        source,
        """        } catch (SQLException ex) {
            String msg = String.format("Unexpected SQLException in '%s' when executing '%s' on [%s]", this, transactionType, databaseType.name());

            throw new RuntimeException(msg, ex);
        }

    }""",
        """        } catch (SQLException ex) {
            String msg = String.format("Unexpected SQLException in '%s' when executing '%s' on [%s]", this, transactionType, databaseType.name());

            throw new RuntimeException(msg, ex);
        }
        return finalStatus;
    }""",
        "Worker doWork return",
    )
    return source


def patch_results(source: str) -> str:
    return replace_once(
        source,
        """    public double requestsPerSecondGoodput() {
        return (double) success.getSampleCount() / (double) nanoseconds * 1e9;
    }""",
        """    public double requestsPerSecondGoodput() {
        return (double) MysqlBenchbaseHook.measuredSuccess() / (double) nanoseconds * 1e9;
    }""",
        "Results measured goodput",
    )


def patch_tatp_insert(source: str) -> str:
    return replace_once(
        source,
        """            } catch (SQLException ex) {
                throw new UserAbortException("Failed to insert a row in " + TATPConstants.TABLENAME_CALL_FORWARDING);
            }""",
        """            } catch (SQLException ex) {
                // Duplicate entries and a missing parent are expected TATP rollbacks.
                if (ex.getErrorCode() != 1062 && ex.getErrorCode() != 1452) {
                    throw ex;
                }
                throw new UserAbortException("Failed to insert a row in " + TATPConstants.TABLENAME_CALL_FORWARDING);
            }""",
        "TATP InsertCallForwarding classification",
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", required=True, type=Path)
    parser.add_argument("--output-dir", required=True, type=Path)
    parser.add_argument("--hook-source", required=True, type=Path)
    args = parser.parse_args()

    source_root = args.source_root.resolve()
    java_root = source_root / "src/main/java"
    output = args.output_dir.resolve()
    if output.exists():
        shutil.rmtree(output)

    files = {
        "com/oltpbenchmark/ThreadBench.java": (
            java_root / "com/oltpbenchmark/ThreadBench.java",
            patch_threadbench,
        ),
        "com/oltpbenchmark/api/Worker.java": (
            java_root / "com/oltpbenchmark/api/Worker.java",
            patch_worker,
        ),
        "com/oltpbenchmark/Results.java": (
            java_root / "com/oltpbenchmark/Results.java",
            patch_results,
        ),
        "com/oltpbenchmark/benchmarks/tatp/procedures/InsertCallForwarding.java": (
            java_root / "com/oltpbenchmark/benchmarks/tatp/procedures/InsertCallForwarding.java",
            patch_tatp_insert,
        ),
    }
    for relative, (source_path, patcher) in files.items():
        if not source_path.is_file():
            raise SystemExit(f"missing BenchBase source file: {source_path}")
        text = patcher(source_path.read_text())
        destination = output / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_text(text)
    hook_destination = output / PACKAGE_DIR / "MysqlBenchbaseHook.java"
    hook_destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(args.hook_source.resolve(), hook_destination)
    print(f"PATCH_BENCHBASE_OK sources=5 output={output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
