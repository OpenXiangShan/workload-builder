import java.io.IOException;
import org.renaissance.Plugin;

/**
 * Unified Renaissance plugin for the XiangShan Linux workloads.
 *
 * <p>After all warmup operations have completed and the harness is about to
 * run the first measured operation, this plugin notifies NEMU to start
 * profiling by invoking {@code /usr/bin/nemu-trap 257} (0x101). Timer
 * interrupts are left enabled, so no 0x100 trap is emitted.
 */
public final class XiangShanPlugin
        implements Plugin.AfterOperationSetUpListener, Plugin.MeasurementResultListener {
    private final String expectedBenchmark =
            property("xiangshan.renaissance.benchmark", "");
    private final int warmupReps =
            Integer.getInteger("xiangshan.renaissance.warmup_reps", 0);
    private final boolean profiling = readProfiling();
    private boolean triggered;

    public XiangShanPlugin() {
        if (warmupReps < 0) {
            throw new IllegalArgumentException("warmup_reps must be non-negative");
        }
    }

    private static String property(String name, String fallback) {
        String value = System.getProperty(name);
        return value == null ? fallback : value;
    }

    private static boolean readProfiling() {
        String value = System.getProperty("xiangshan.renaissance.profiling");
        if (value == null) {
            value = System.getenv("RENAISSANCE_PROFILING");
        }
        if (value == null || value.isEmpty() || "1".equals(value)) {
            return true;
        }
        if ("0".equals(value)) {
            return false;
        }
        throw new IllegalArgumentException("RENAISSANCE_PROFILING must be 0 or 1: " + value);
    }

    private boolean appliesTo(String benchmark) {
        return expectedBenchmark.isEmpty() || expectedBenchmark.equals(benchmark);
    }

    @Override
    public void afterOperationSetUp(String benchmark, int index, boolean last) {
        if (!appliesTo(benchmark) || index != warmupReps || triggered) {
            return;
        }
        triggered = true;
        System.out.println("RENAISSANCE_WARMUP_DONE benchmark=" + benchmark + " index=" + index);
        if (profiling) {
            System.out.println("RENAISSANCE_ROI_BEGIN benchmark=" + benchmark);
            System.out.flush();
            runNemuTrap("257");
        } else {
            System.out.println("RENAISSANCE_PROFILING_DISABLED benchmark=" + benchmark);
            System.out.flush();
        }
    }

    @Override
    public void onMeasurementResult(String benchmark, String metric, long value) {
        if (!appliesTo(benchmark) || !"duration_ns".equals(metric)) {
            return;
        }
        if (value <= 0) {
            throw new IllegalStateException("Invalid measured duration: " + value);
        }
    }

    private static void runNemuTrap(String code) {
        try {
            int status = new ProcessBuilder("/usr/bin/nemu-trap", code)
                    .inheritIO().start().waitFor();
            if (status != 0) {
                throw new IllegalStateException("nemu-trap exited with status " + status);
            }
        } catch (IOException exception) {
            throw new IllegalStateException("could not run /usr/bin/nemu-trap", exception);
        } catch (InterruptedException exception) {
            Thread.currentThread().interrupt();
            throw new IllegalStateException("interrupted while waiting for nemu-trap", exception);
        }
    }
}
