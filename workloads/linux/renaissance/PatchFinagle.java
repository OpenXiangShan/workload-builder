import java.nio.file.Files;
import java.nio.file.Path;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.ClassVisitor;
import org.objectweb.asm.ClassWriter;
import org.objectweb.asm.MethodVisitor;
import static org.objectweb.asm.Opcodes.*;

/**
 * Adapts the pinned Finagle HTTP benchmark classes for single-hart loopback
 * runs: bind explicitly to 127.0.0.1:0, require HTTP 200 for each counted
 * response, and await the server close future during teardown.
 */
final class PatchFinagle {
    public static void main(String[] args) throws Exception {
        Path path = Path.of(args[0]);
        boolean worker = path.getFileName().toString().endsWith("$WorkerThread.class");
        int[] edits = new int[2];
        ClassReader source = new ClassReader(Files.readAllBytes(path));
        ClassWriter target = new ClassWriter(source, ClassWriter.COMPUTE_MAXS);
        source.accept(new ClassVisitor(ASM9, target) {
            @Override
            public MethodVisitor visitMethod(int access, String name, String descriptor,
                    String signature, String[] exceptions) {
                MethodVisitor output = super.visitMethod(access, name, descriptor, signature, exceptions);
                return new MethodVisitor(ASM9, output) {
                    private boolean discardCloseFuture;

                    @Override
                    public void visitCode() {
                        super.visitCode();
                        if (worker && name.equals("$anonfun$run$1") && descriptor.endsWith(
                                ";Lcom/twitter/finagle/http/Response;)V")) {
                            edits[0]++;
                            // Fail the worker on a non-200 response before it contributes any bytes.
                            super.visitVarInsn(ALOAD, 1);
                            super.visitMethodInsn(INVOKEVIRTUAL, "com/twitter/finagle/http/Response",
                                    "statusCode", "()I", false);
                            super.visitIntInsn(SIPUSH, 200);
                            super.visitInsn(ISUB);
                            super.visitInsn(ICONST_1);
                            super.visitMethodInsn(INVOKESTATIC, "java/util/Objects",
                                    "checkIndex", "(II)I", false);
                            super.visitInsn(POP);
                        }
                    }

                    @Override
                    public void visitLdcInsn(Object value) {
                        if (!worker && name.equals("setUpBeforeAll") && ":0".equals(value)) {
                            value = "127.0.0.1:0";
                            edits[0]++;
                        }
                        super.visitLdcInsn(value);
                    }

                    @Override
                    public void visitMethodInsn(int opcode, String owner, String method,
                            String desc, boolean isInterface) {
                        super.visitMethodInsn(opcode, owner, method, desc, isInterface);
                        discardCloseFuture = !worker && name.equals("tearDownAfterAll")
                                && owner.equals("com/twitter/finagle/ListeningServer")
                                && method.equals("close") && desc.equals("()Lcom/twitter/util/Future;");
                    }

                    @Override
                    public void visitInsn(int opcode) {
                        if (discardCloseFuture) {
                            if (opcode != POP) {
                                throw new IllegalStateException("Unexpected Finagle close sequence");
                            }
                            edits[1]++;
                            discardCloseFuture = false;
                            super.visitFieldInsn(GETSTATIC, "com/twitter/util/Await$", "MODULE$",
                                    "Lcom/twitter/util/Await$;");
                            super.visitInsn(SWAP);
                            super.visitMethodInsn(INVOKEVIRTUAL, "com/twitter/util/Await$", "result",
                                    "(Lcom/twitter/util/Awaitable;)Ljava/lang/Object;", false);
                        }
                        super.visitInsn(opcode);
                    }
                };
            }
        }, 0);
        if (edits[0] != 1 || edits[1] != (worker ? 0 : 1)) {
            throw new IllegalStateException("Unexpected Finagle bytecode " + path);
        }
        Files.write(path, target.toByteArray());
    }
}
