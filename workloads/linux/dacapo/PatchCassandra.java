import java.nio.file.Files;
import java.nio.file.Path;
import org.objectweb.asm.*;

import static org.objectweb.asm.Opcodes.*;

/** Apply compatibility edits to classes from the audited Chopin distribution. */
public final class PatchCassandra {
    public static void main(String[] args) throws Exception {
        Path file = Path.of(args[0]);
        ClassReader reader = new ClassReader(Files.readAllBytes(file));
        ClassWriter writer = new ClassWriter(reader, ClassWriter.COMPUTE_MAXS);
        int[] edits = {0};
        reader.accept(new ClassVisitor(ASM9, writer) {
            @Override
            public MethodVisitor visitMethod(int access, String name, String descriptor,
                                              String signature, String[] exceptions) {
                MethodVisitor downstream = super.visitMethod(access, name, descriptor, signature, exceptions);
                String owner = reader.getClassName();
                if (args.length == 2 && args[1].equals("seed-ycsb")) {
                    return new MethodVisitor(ASM9, downstream) {
                        @Override
                        public void visitMethodInsn(int op, String target, String called,
                                                    String desc, boolean itf) {
                            if (!target.equals("java/util/concurrent/ThreadLocalRandom")) {
                                super.visitMethodInsn(op, target, called, desc, itf);
                            } else if (called.equals("current") && op == INVOKESTATIC) {
                                super.visitMethodInsn(INVOKESTATIC, "CassandraSupport",
                                                      "random", "()Ljava/util/Random;", false);
                                edits[0]++;
                            } else {
                                super.visitMethodInsn(INVOKEVIRTUAL, "java/util/Random", called,
                                                      desc, false);
                            }
                        }
                    };
                }
                if (owner.equals("org/dacapo/harness/Cassandra") && name.equals("prepareYCSBCQL")) {
                    return new MethodVisitor(ASM9, downstream) {
                        @Override
                        public void visitMethodInsn(int op, String target, String called,
                                                    String desc, boolean itf) {
                            if (target.equals("java/lang/reflect/Method") && called.equals("invoke")) {
                                super.visitMethodInsn(op, target, called, desc, itf);
                                if (++invocations == 10) {
                                    visitVarInsn(ALOAD, 1);
                                    super.visitMethodInsn(INVOKESTATIC, "CassandraSupport",
                                                          "closeCluster", "(Ljava/lang/Object;)V", false);
                                    edits[0]++;
                                }
                                return;
                            }
                            super.visitMethodInsn(op, target, called, desc, itf);
                        }
                        private int invocations;
                    };
                }
                if (owner.equals("org/dacapo/harness/Cassandra") && name.equals("cleanup")) {
                    return new MethodVisitor(ASM9, downstream) {
                        @Override
                        public void visitCode() {
                            super.visitCode();
                            visitVarInsn(ALOAD, 0);
                            visitFieldInsn(GETFIELD, owner, "cassandra", "Ljava/lang/Object;");
                            visitMethodInsn(INVOKESTATIC, "CassandraSupport", "shutdown",
                                            "(Ljava/lang/Object;)V", false);
                            edits[0]++;
                        }
                    };
                }
                if (owner.equals("site/ycsb/Client") && name.equals("exportMeasurements")) {
                    return new MethodVisitor(ASM9, downstream) {
                        @Override
                        public void visitCode() {
                            super.visitCode();
                            visitVarInsn(ALOAD, 0);
                            visitMethodInsn(INVOKESTATIC, "CassandraSupport", "export",
                                            "(Ljava/util/Properties;)V", false);
                            edits[0]++;
                        }

                        @Override
                        public void visitInsn(int opcode) {
                            if (opcode == RETURN) {
                                visitVarInsn(ALOAD, 4);
                                visitMethodInsn(INVOKEINTERFACE,
                                                "site/ycsb/measurements/exporter/MeasurementsExporter",
                                                "close", "()V", true);
                            }
                            super.visitInsn(opcode);
                        }
                    };
                }
                if (owner.equals("org/apache/cassandra/utils/memory/MemoryUtil") &&
                    (name.equals("allocate") || name.equals("free"))) {
                    boolean allocate = name.equals("allocate");
                    downstream.visitCode();
                    downstream.visitFieldInsn(GETSTATIC, owner, "unsafe", "Lsun/misc/Unsafe;");
                    downstream.visitVarInsn(LLOAD, 0);
                    downstream.visitMethodInsn(INVOKEVIRTUAL, "sun/misc/Unsafe",
                                                allocate ? "allocateMemory" : "freeMemory",
                                                descriptor, false);
                    downstream.visitInsn(allocate ? LRETURN : RETURN);
                    downstream.visitMaxs(3, 2);
                    downstream.visitEnd();
                    edits[0]++;
                    return null;
                }
                if (owner.equals("org/apache/cassandra/utils/NativeLibrary") &&
                    (name.equals("tryOpenDirectory") || (name.equals("trySkipCache") &&
                    descriptor.equals("(IJILjava/lang/String;)V")))) {
                    downstream.visitCode();
                    if (name.equals("tryOpenDirectory")) {
                        downstream.visitInsn(ICONST_M1);
                        downstream.visitInsn(IRETURN);
                    } else {
                        // posix_fadvise is a page-cache hint and guest files are on tmpfs.
                        downstream.visitInsn(RETURN);
                    }
                    downstream.visitMaxs(1, 5);
                    downstream.visitEnd();
                    edits[0]++;
                    return null;
                }
                if (owner.equals("org/apache/cassandra/db/lifecycle/LogReplica") &&
                    name.equals("syncDirectory")) {
                    downstream.visitCode();
                    downstream.visitVarInsn(ALOAD, 0);
                    downstream.visitMethodInsn(INVOKEVIRTUAL, owner, "getDirectory",
                                                "()Ljava/lang/String;", false);
                    downstream.visitMethodInsn(INVOKESTATIC, "CassandraSupport",
                                                "syncDirectory", "(Ljava/lang/String;)V", false);
                    downstream.visitInsn(RETURN);
                    downstream.visitMaxs(1, 1);
                    downstream.visitEnd();
                    edits[0]++;
                    return null;
                }
                if (owner.endsWith("SnappyCompressor") && name.equals("<clinit>")) {
                    // The loopback CQL client uses Compression.NONE.
                    downstream.visitCode();
                    downstream.visitInsn(ACONST_NULL);
                    String type = owner.startsWith("com/datastax/")
                        ? "Lcom/datastax/driver/core/FrameCompressor;" : "L" + owner + ";";
                    downstream.visitFieldInsn(PUTSTATIC, owner, "instance", type);
                    downstream.visitInsn(RETURN);
                    downstream.visitMaxs(1, 0);
                    downstream.visitEnd();
                    edits[0]++;
                    return null;
                }
                if (owner.equals("org/apache/cassandra/hints/HintsCatalog") &&
                    name.equals("fsyncDirectory")) {
                    downstream.visitCode();
                    downstream.visitVarInsn(ALOAD, 0);
                    downstream.visitFieldInsn(GETFIELD, owner, "hintsDirectory",
                                              "Lorg/apache/cassandra/io/util/File;");
                    downstream.visitMethodInsn(INVOKEVIRTUAL, "org/apache/cassandra/io/util/File",
                                                "absolutePath", "()Ljava/lang/String;", false);
                    downstream.visitMethodInsn(INVOKESTATIC, "CassandraSupport",
                                                "syncDirectory", "(Ljava/lang/String;)V", false);
                    downstream.visitInsn(RETURN);
                    downstream.visitMaxs(1, 1);
                    downstream.visitEnd();
                    edits[0]++;
                    return null;
                }
                if (owner.equals("org/apache/cassandra/utils/SigarLibrary") && name.equals("<init>")) {
                    downstream.visitCode();
                    downstream.visitVarInsn(ALOAD, 0);
                    downstream.visitMethodInsn(INVOKESPECIAL, "java/lang/Object", "<init>", "()V", false);
                    downstream.visitVarInsn(ALOAD, 0);
                    downstream.visitLdcInsn(Type.getObjectType(owner));
                    downstream.visitMethodInsn(INVOKESTATIC, "org/slf4j/Logger" + "Fac" + "tory", "getLogger",
                                                "(Ljava/lang/Class;)Lorg/slf4j/Logger;", false);
                    downstream.visitFieldInsn(PUTFIELD, owner, "logger", "Lorg/slf4j/Logger;");
                    downstream.visitInsn(RETURN);
                    downstream.visitMaxs(2, 1);
                    downstream.visitEnd();
                    edits[0]++;
                    return null;
                }
                if (owner.equals("org/apache/cassandra/service/StartupChecks$7") &&
                    name.equals("execute")) {
                    // This startup check only requires JNA. The guest intentionally uses tmpfs.
                    downstream.visitCode();
                    downstream.visitInsn(RETURN);
                    downstream.visitMaxs(0, 2);
                    downstream.visitEnd();
                    edits[0]++;
                    return null;
                }
                if (owner.equals("site/ycsb/measurements/Measurements") && name.equals("setProperties")) {
                    return new MethodVisitor(ASM9, downstream) {
                        @Override
                        public void visitCode() {
                            super.visitCode();
                            visitInsn(ACONST_NULL);
                            visitFieldInsn(PUTSTATIC, owner, "singleton",
                                            "Lsite/ycsb/measurements/Measurements;");
                            edits[0]++;
                        }
                    };
                }
                if (owner.equals("org/apache/cassandra/utils/NativeLibraryLinux") &&
                    name.equals("<clinit>")) {
                    downstream.visitCode();
                    downstream.visitLdcInsn(Type.getObjectType(owner));
                    downstream.visitMethodInsn(INVOKESTATIC, "org/slf4j/Logger" + "Fac" + "tory", "getLogger",
                                                "(Ljava/lang/Class;)Lorg/slf4j/Logger;", false);
                    downstream.visitFieldInsn(PUTSTATIC, owner, "logger", "Lorg/slf4j/Logger;");
                    downstream.visitInsn(RETURN);
                    downstream.visitMaxs(1, 0);
                    downstream.visitEnd();
                    edits[0]++;
                    return null;
                }
                if (owner.startsWith("net/jpountz/") && name.equals("fastestInstance")) {
                    downstream.visitCode();
                    downstream.visitMethodInsn(INVOKESTATIC, owner, "fastestJavaInstance", descriptor, false);
                    downstream.visitInsn(ARETURN);
                    downstream.visitMaxs(1, 0);
                    downstream.visitEnd();
                    edits[0]++;
                    return null;
                }
                return downstream;
            }
        }, 0);
        if (args.length == 2 ? edits[0] == 0 : edits[0] != (reader.getClassName().equals("org/apache/cassandra/utils/memory/MemoryUtil") ||
                       reader.getClassName().equals("org/apache/cassandra/utils/NativeLibrary") ||
                       reader.getClassName().equals("org/dacapo/harness/Cassandra") ? 2 : 1)) {
            throw new IllegalStateException(reader.getClassName() + " edits=" + edits[0]);
        }
        Files.write(file, writer.toByteArray());
    }
}
