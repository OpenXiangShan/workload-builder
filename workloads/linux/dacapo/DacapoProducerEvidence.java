import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.util.Map;
import java.util.concurrent.atomic.AtomicLong;
import org.apache.kafka.clients.producer.ProducerInterceptor;
import org.apache.kafka.clients.producer.ProducerRecord;
import org.apache.kafka.clients.producer.RecordMetadata;

/** Count producer acknowledgements and append one evidence line per producer. */
public final class DacapoProducerEvidence implements ProducerInterceptor<byte[], byte[]> {
    private final AtomicLong sent = new AtomicLong();
    private final AtomicLong ok = new AtomicLong();
    private final AtomicLong failed = new AtomicLong();

    @Override
    public void configure(Map<String, ?> configs) {
    }

    @Override
    public ProducerRecord<byte[], byte[]> onSend(ProducerRecord<byte[], byte[]> record) {
        sent.incrementAndGet();
        return record;
    }

    @Override
    public void onAcknowledgement(RecordMetadata metadata, Exception exception) {
        if (exception != null || metadata == null || !metadata.hasOffset()) {
            failed.incrementAndGet();
            return;
        }
        ok.incrementAndGet();
    }

    @Override
    public void close() {
        String target = System.getProperty("dacapo.kafka.evidence");
        if (target == null || target.isEmpty()) {
            throw new IllegalStateException("dacapo.kafka.evidence is not configured");
        }
        String line = "KAFKA_ACKS sent=" + sent.get() + " ok=" + ok.get()
            + " failed=" + failed.get() + "\n";
        try {
            synchronized (DacapoProducerEvidence.class) {
                Files.writeString(Path.of(target), line,
                    StandardOpenOption.CREATE, StandardOpenOption.APPEND);
            }
        } catch (IOException error) {
            throw new IllegalStateException("cannot write Kafka producer evidence", error);
        }
    }
}
