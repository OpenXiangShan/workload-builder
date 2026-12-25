import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.channels.FileChannel;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.util.Properties;
import java.util.Random;

/** Keep actual YCSB results and drain the in-process server before JVM exit. */
public final class CassandraSupport {
    private static int exports;
    private static final Random RANDOM = new Random(20261204L);

    public static Random random() {
        return RANDOM;
    }

    public static void export(Properties props) {
        String scratch = System.getProperty("dacapo.cassandra.scratch");
        props.setProperty("exportfile", Path.of(scratch, "ycsb-" + (++exports) + ".csv").toString());
    }

    public static void syncDirectory(String directory) {
        try (var channel = FileChannel.open(Path.of(directory), StandardOpenOption.READ)) {
            channel.force(true);
        } catch (IOException error) {
            throw new UncheckedIOException("Cassandra hints directory sync failed", error);
        }
    }

    public static void closeCluster(Object session) {
        try {
            var accessor = session.getClass().getMethod("getCluster");
            accessor.setAccessible(true);
            ((AutoCloseable) accessor.invoke(session)).close();
        } catch (Exception error) {
            throw new IllegalStateException("Failed to close the CQL schema session cluster", error);
        }
    }

    public static void shutdown(Object service) {
        try {
            service.getClass().getMethod("stop").invoke(service);
            Class<?> storage = Class.forName("org.apache.cassandra.service.StorageService", true,
                                             service.getClass().getClassLoader());
            Object node = storage.getField("instance").get(null);
            storage.getMethod("drain").invoke(node);
            if (!Boolean.TRUE.equals(storage.getMethod("isDrained").invoke(node))) {
                throw new IllegalStateException("Cassandra did not drain");
            }
            System.err.println("DACAPO_CASSANDRA_SERVER_STOPPED");
        } catch (ReflectiveOperationException error) {
            throw new IllegalStateException("Cassandra shutdown failed", error);
        }
    }
}
