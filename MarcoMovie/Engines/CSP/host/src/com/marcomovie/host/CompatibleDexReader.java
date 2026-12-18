package com.marcomovie.host;

import com.googlecode.d2j.DexConstants;
import com.googlecode.d2j.Method;
import com.googlecode.d2j.node.DexClassNode;
import com.googlecode.d2j.node.DexFieldNode;
import com.googlecode.d2j.node.DexFileNode;
import com.googlecode.d2j.node.DexMethodNode;
import com.googlecode.d2j.node.insn.DexStmtNode;
import com.googlecode.d2j.node.insn.MethodStmtNode;
import com.googlecode.d2j.node.insn.TypeStmtNode;
import com.googlecode.d2j.reader.DexFileReader;
import com.googlecode.d2j.reader.Op;
import com.googlecode.d2j.visitors.DexCodeVisitor;
import com.googlecode.d2j.visitors.DexFileVisitor;

import java.util.HashMap;
import java.util.List;
import java.util.Map;

/** 在 dex2jar 已读入的节点上恢复 JVM 要求的字段常量与构造方法约束。 */
final class CompatibleDexReader extends DexFileReader {
    private static final String OBJECT = "Ljava/lang/Object;";

    CompatibleDexReader(byte[] data) {
        super(data);
    }

    @Override public void accept(DexFileVisitor visitor, int config) {
        super.accept(visitor, config);
        if (!(visitor instanceof DexFileNode)) return;
        List<DexClassNode> classes = ((DexFileNode) visitor).clzs;
        Map<String, DexClassNode> directSubclasses = new HashMap<>();
        for (DexClassNode type : classes) {
            if (OBJECT.equals(type.superClass) && (type.access & DexConstants.ACC_INTERFACE) == 0) {
                directSubclasses.put(type.className, type);
            }
            if (type.fields == null) continue;
            for (DexFieldNode field : type.fields) {
                // 非 String 字段的字符串占位值不能写入 class 的 ConstantValue。
                if (field.cst instanceof String && !"Ljava/lang/String;".equals(field.field.getType())) {
                    field.cst = null;
                }
            }
        }
        for (DexClassNode type : classes) {
            if (type.methods == null) continue;
            // 恢复内联的构造方法可能向当前类追加一个方法。
            int count = type.methods.size();
            for (int i = 0; i < count; i++) {
                DexMethodNode method = type.methods.get(i);
                if (method.codeNode != null) {
                    restoreConstructors(method.codeNode.stmts, directSubclasses);
                }
            }
        }
    }

    // DEX 优化器可将空构造器内联为 new T; invoke-direct Object.<init>()。
    // dex2jar 会据后者错误地分配 Object，随后访问 T 的字段即触发 VerifyError。
    private static void restoreConstructors(List<DexStmtNode> body, Map<String, DexClassNode> classes) {
        for (int i = 1; i < body.size(); i++) {
            if (body.get(i - 1).op != Op.NEW_INSTANCE || !isObjectInit(body.get(i))) continue;
            TypeStmtNode allocation = (TypeStmtNode) body.get(i - 1);
            MethodStmtNode init = (MethodStmtNode) body.get(i);
            DexClassNode target = classes.get(allocation.type);
            if (target == null || init.args[0] != allocation.a) continue;
            Method constructor = new Method(allocation.type, "<init>", init.method.getProto());
            if (ensureTrivialConstructor(target, constructor, init.method)) {
                body.set(i, new MethodStmtNode(init.op, init.args, constructor));
            }
        }
    }

    private static boolean isObjectInit(DexStmtNode stmt) {
        if (stmt.op != Op.INVOKE_DIRECT && stmt.op != Op.INVOKE_DIRECT_RANGE) return false;
        MethodStmtNode init = (MethodStmtNode) stmt;
        return init.args.length == 1 && OBJECT.equals(init.method.getOwner())
                && "<init>".equals(init.method.getName()) && "()V".equals(init.method.getDesc());
    }

    private static boolean ensureTrivialConstructor(DexClassNode type, Method constructor, Method parent) {
        if (type.methods != null) {
            for (DexMethodNode method : type.methods) {
                if (!constructor.equals(method.method)) continue;
                if (method.codeNode == null) return false;
                List<DexStmtNode> body = method.codeNode.stmts;
                return body.size() == 2 && isObjectInit(body.get(0)) && body.get(1).op == Op.RETURN_VOID;
            }
        }
        // 空构造器的所有调用均被内联时，DEX 可能已删除该方法。
        int access = DexConstants.ACC_PUBLIC | DexConstants.ACC_CONSTRUCTOR | DexConstants.ACC_SYNTHETIC;
        DexCodeVisitor code = type.visitMethod(access, constructor).visitCode();
        code.visitRegister(1);
        code.visitMethodStmt(Op.INVOKE_DIRECT, new int[] {0}, parent);
        code.visitStmt0R(Op.RETURN_VOID);
        code.visitEnd();
        return true;
    }
}
