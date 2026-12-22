import java.io.IOException;
import java.lang.reflect.Method;
import org.dacapo.harness.Callback;
import org.dacapo.harness.CommandLineArgs;

/**
 * Start NEMU SimPoint profiling once after the configured warmup iterations
 * have validated, and shut down the in-process H2O service before JVM exit.
 */
public final class XiangShanCallback extends Callback {
    private final int warmupIters;
    private int iteration;
    private int completed;
    private int springRequests;
    private boolean profilingStarted;
    private boolean h2oShutdownRegistered;

    public XiangShanCallback(CommandLineArgs args) {
        super(args);
        int warmup = Integer.getInteger("dacapo.warmup_iters", 0);
        int total = Integer.getInteger("dacapo.iters", 0);
        if (warmup < 0) {
            throw new IllegalArgumentException("dacapo.warmup_iters must be non-negative");
        }
        if (total > 0) {
            warmup = Math.min(warmup, total - 1);
        }
        warmupIters = Math.max(0, warmup);
    }

    @Override
    protected void start(String benchmark, boolean warmup) {
        if (!h2oShutdownRegistered && "h2o".equals(benchmark)) {
            h2oShutdownRegistered = true;
            registerH2OShutdown();
        }
        super.start(benchmark, warmup);
        ++iteration;
        if (completed != iteration - 1) {
            throw new IllegalStateException(
                "DaCapo iteration " + (iteration - 1) + " did not validate");
        }
        if (profilingStarted || iteration != warmupIters + 1) {
            return;
        }
        profilingStarted = true;
        String profiling = System.getProperty("dacapo.profiling");
        if (profiling == null) {
            profiling = System.getenv("DACAPO_PROFILING");
        }
        if (profiling != null && !"1".equals(profiling)) {
            return;
        }
        try {
            int status = new ProcessBuilder("/usr/bin/nemu-trap", "257")
                .inheritIO().start().waitFor();
            if (status != 0) {
                throw new IllegalStateException("dacapo ROI trap exited with " + status);
            }
        } catch (IOException error) {
            throw new IllegalStateException("dacapo ROI trap failed", error);
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            throw new IllegalStateException("dacapo ROI trap interrupted", error);
        }
    }

    @Override
    protected void complete(String benchmark, boolean valid, boolean warmup) {
        super.complete(benchmark, valid, warmup);
        if (!valid) {
            throw new IllegalStateException("DaCapo validation failed at iteration " + iteration);
        }
        if (completed + 1 != iteration) {
            throw new IllegalStateException("DaCapo iteration ordering error at " + iteration);
        }
        if ("spring".equals(benchmark)) {
            int expected = Integer.getInteger("dacapo.spring.requests", 0);
            if (expected > 0 && springRequests != expected) {
                throw new IllegalStateException(
                    "Spring iteration " + iteration + " completed " + springRequests
                    + " requests, expected " + expected);
            }
        }
        ++completed;
    }

    @Override
    public void requestsStarting() {
        springRequests = 0;
    }

    @Override
    public void requestEnd(int index) {
        ++springRequests;
    }

    private static void registerH2OShutdown() {
        try {
            ClassLoader loader = Thread.currentThread().getContextClassLoader();
            Method closeAll = Class.forName("water.H2O", false, loader).getMethod("closeAll");
            Runtime.getRuntime().addShutdownHook(new Thread(() -> {
                try {
                    closeAll.invoke(null);
                    System.err.println("DACAPO_H2O_SERVICE_CLOSED");
                } catch (ReflectiveOperationException error) {
                    System.err.println("DACAPO_H2O_SHUTDOWN_FAILED " + error);
                }
            }, "dacapo-h2o-shutdown"));
        } catch (ReflectiveOperationException error) {
            throw new IllegalStateException("could not register H2O shutdown hook", error);
        }
    }
}
