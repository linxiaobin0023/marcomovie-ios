package com.marcomovie.host;

import com.googlecode.d2j.DexConstants;
import com.googlecode.d2j.Method;
import com.googlecode.d2j.Proto;
import com.googlecode.d2j.node.DexClassNode;
import com.googlecode.d2j.node.DexFieldNode;
import com.googlecode.d2j.node.DexFileNode;
import com.googlecode.d2j.node.DexMethodNode;
import com.googlecode.d2j.node.insn.ConstStmtNode;
import com.googlecode.d2j.node.insn.DexLabelStmtNode;
import com.googlecode.d2j.node.insn.DexStmtNode;
import com.googlecode.d2j.node.insn.FieldStmtNode;
import com.googlecode.d2j.node.insn.MethodStmtNode;
import com.googlecode.d2j.node.insn.Stmt1RNode;
import com.googlecode.d2j.node.insn.Stmt2R1NNode;
import com.googlecode.d2j.node.insn.Stmt2RNode;
import com.googlecode.d2j.node.insn.Stmt3RNode;
import com.googlecode.d2j.node.insn.TypeStmtNode;
import com.googlecode.d2j.reader.DexFileReader;
import com.googlecode.d2j.reader.Op;
import com.googlecode.d2j.visitors.DexCodeVisitor;
import com.googlecode.d2j.visitors.DexFileVisitor;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * 在 dex2jar 已读入的 DEX 节点上恢复 JVM 要求的字段常量与构造方法约束。
 *
 * R8/D8 优化器会在 DEX 里内联各级空构造器，产生两种在 ART 合法但
 * dex2jar/HotSpot 会损坏类型的形态：
 *   1. `new-instance rX, LSub; ... invoke-direct {rX, ...}, LAncestor.<init>(proto)`
 *      （中间可夹任意指令、move-object 别名，且 Sub→Ancestor 可跨多级继承）。
 *      若不在 dex2jar 前恢复，dex2jar 会丢弃 Sub 降级为 `new Ancestor`，
 *      后续 invokevirtual 在关验证器的 iOS OpenJDK Zero 上按错误 vtable
 *      索引解引用触发 SIGSEGV/SIGABRT（即 AiNew/AiPan/AiQw "PAC 崩溃" 根因）。
 *   2. `Sub.<init>` 内 `invoke-direct {this, ...}, LGrandParent.<init>(proto)`
 *      跳过直接父类，JVM 验证器要求必须调用直接父类构造器。
 *
 * 在 DEX 转 IR 前把上述两类调用改写为指向精确分配类 / 直接父类，并沿类层级
 * 向上补齐缺失的纯转发构造器，从源头保留全部真实类型，无需事后猜测。
 */
final class CompatibleDexReader extends DexFileReader {
    private static final String OBJECT = "Ljava/lang/Object;";

    private static final class AllocToken {
        final String type;
        AllocToken(String type) {
            this.type = type;
        }
    }

    CompatibleDexReader(byte[] data) {
        super(data);
    }

    @Override public void accept(DexFileVisitor visitor, int config) {
        super.accept(visitor, config);
        if (!(visitor instanceof DexFileNode)) return;
        List<DexClassNode> classes = ((DexFileNode) visitor).clzs;
        Map<String, DexClassNode> classMap = new HashMap<String, DexClassNode>();
        for (DexClassNode type : classes) {
            if ((type.access & DexConstants.ACC_INTERFACE) == 0) {
                classMap.put(type.className, type);
            }
            if (type.fields == null) continue;
            for (DexFieldNode field : type.fields) {
                // 非 String 字段的字符串占位值不能写入 class 的 ConstantValue。
                if (field.cst instanceof String
                        && !"Ljava/lang/String;".equals(field.field.getType())) {
                    field.cst = null;
                }
            }
        }
        for (DexClassNode type : classes) {
            if (type.methods == null) continue;
            // 恢复内联构造器可能向当前类追加合成方法，只遍历原始方法。
            int count = type.methods.size();
            for (int i = 0; i < count; i++) {
                DexMethodNode method = type.methods.get(i);
                if (method.codeNode != null && method.codeNode.stmts != null) {
                    restoreConstructors(type, method, classMap);
                }
            }
        }
    }

    private static void restoreConstructors(DexClassNode ownerClass,
                                            DexMethodNode method,
                                            Map<String, DexClassNode> classMap) {
        List<DexStmtNode> body = method.codeNode.stmts;
        boolean isInit = "<init>".equals(method.method.getName());
        int thisReg = -1;
        if (isInit && (method.access & DexConstants.ACC_STATIC) == 0) {
            int paramRegs = countParamWords(method.method.getParameterTypes()) + 1;
            int candidate = method.codeNode.totalRegister - paramRegs;
            if (candidate >= 0) thisReg = candidate;
        }
        Map<Integer, AllocToken> uninit = new HashMap<Integer, AllocToken>();
        for (int i = 0; i < body.size(); i++) {
            DexStmtNode stmt = body.get(i);
            if (stmt == null || stmt instanceof DexLabelStmtNode) continue;
            Op op = stmt.op;
            if (op == null) continue;
            if (op == Op.NEW_INSTANCE) {
                TypeStmtNode alloc = (TypeStmtNode) stmt;
                uninit.put(alloc.a, new AllocToken(alloc.type));
                continue;
            }
            if (isMoveObject(op)) {
                Stmt2RNode mv = (Stmt2RNode) stmt;
                AllocToken token = uninit.get(mv.b);
                if (token != null) {
                    uninit.put(mv.a, token);
                } else {
                    uninit.remove(mv.a);
                }
                continue;
            }
            if (isInvokeDirect(op)) {
                MethodStmtNode call = (MethodStmtNode) stmt;
                if ("<init>".equals(call.method.getName()) && call.args.length > 0) {
                    int recv = call.args[0];
                    AllocToken token = uninit.get(recv);
                    if (token != null) {
                        clearToken(uninit, token);
                        String allocType = token.type;
                        String calledOwner = call.method.getOwner();
                        if (!allocType.equals(calledOwner)
                                && isStrictAncestor(calledOwner, allocType, classMap)
                                && ensureChainingChain(allocType, calledOwner,
                                        call.method.getProto(), classMap)) {
                            Method ctor = new Method(
                                    allocType, "<init>", call.method.getProto());
                            body.set(i, new MethodStmtNode(op, call.args, ctor));
                        }
                        continue;
                    }
                    if (isInit && recv == thisReg && ownerClass.superClass != null) {
                        String calledOwner = call.method.getOwner();
                        String directSuper = ownerClass.superClass;
                        if (!ownerClass.className.equals(calledOwner)
                                && !directSuper.equals(calledOwner)
                                && isStrictAncestor(calledOwner, directSuper, classMap)
                                && ensureChainingChain(directSuper, calledOwner,
                                        call.method.getProto(), classMap)) {
                            Method ctor = new Method(
                                    directSuper, "<init>", call.method.getProto());
                            body.set(i, new MethodStmtNode(op, call.args, ctor));
                        }
                    }
                }
                continue;
            }
            clearWrittenRegister(uninit, stmt, op);
        }
    }

    private static void clearToken(Map<Integer, AllocToken> uninit, AllocToken target) {
        Iterator<Map.Entry<Integer, AllocToken>> it = uninit.entrySet().iterator();
        while (it.hasNext()) {
            if (it.next().getValue() == target) it.remove();
        }
    }

    private static void clearWrittenRegister(Map<Integer, AllocToken> uninit,
                                             DexStmtNode stmt, Op op) {
        if (uninit.isEmpty()) return;
        if (stmt instanceof ConstStmtNode) {
            uninit.remove(((ConstStmtNode) stmt).a);
        } else if (stmt instanceof TypeStmtNode) {
            if (op == Op.NEW_ARRAY || op == Op.INSTANCE_OF) {
                uninit.remove(((TypeStmtNode) stmt).a);
            }
        } else if (stmt instanceof FieldStmtNode) {
            String name = op.name();
            if (name.startsWith("IGET") || name.startsWith("SGET")) {
                uninit.remove(((FieldStmtNode) stmt).a);
            }
        } else if (stmt instanceof Stmt1RNode) {
            String name = op.name();
            if (name.startsWith("MOVE_RESULT") || op == Op.MOVE_EXCEPTION) {
                uninit.remove(((Stmt1RNode) stmt).a);
            }
        } else if (stmt instanceof Stmt2RNode) {
            String name = op.name();
            if (!name.startsWith("IF_") && !name.startsWith("IPUT")
                    && !name.startsWith("APUT")) {
                uninit.remove(((Stmt2RNode) stmt).a);
            }
        } else if (stmt instanceof Stmt2R1NNode) {
            uninit.remove(((Stmt2R1NNode) stmt).distReg);
        } else if (stmt instanceof Stmt3RNode) {
            if (!op.name().startsWith("APUT")) {
                uninit.remove(((Stmt3RNode) stmt).a);
            }
        }
    }

    private static boolean isMoveObject(Op op) {
        return op == Op.MOVE_OBJECT
                || op == Op.MOVE_OBJECT_FROM16
                || op == Op.MOVE_OBJECT_16;
    }

    private static boolean isInvokeDirect(Op op) {
        return op == Op.INVOKE_DIRECT || op == Op.INVOKE_DIRECT_RANGE;
    }

    private static boolean isStrictAncestor(String ancestor, String child,
                                            Map<String, DexClassNode> classMap) {
        if (ancestor == null || child == null || ancestor.equals(child)) {
            return false;
        }
        String cur = child;
        Set<String> seen = new HashSet<String>();
        while (cur != null && seen.add(cur)) {
            DexClassNode node = classMap.get(cur);
            if (node == null) return false;
            String sup = node.superClass;
            if (ancestor.equals(sup)) return true;
            if (OBJECT.equals(ancestor) && sup != null && !classMap.containsKey(sup)) {
                // 链条进入外部类（java.*/android.*），不能在外部类上合成构造器。
                return false;
            }
            cur = sup;
        }
        return false;
    }

    /**
     * 沿 startType → ... → targetAncestor（不含 targetAncestor）逐级确认或合成
     * 同签名纯转发构造器。若链上任意类已存在非平凡同签名构造器则返回 false，
     * 避免把带副作用的既有构造器误套到 R8 跳过的调用点上。
     */
    private static boolean ensureChainingChain(String startType,
                                               String targetAncestor,
                                               Proto proto,
                                               Map<String, DexClassNode> classMap) {
        List<DexClassNode> chain = new ArrayList<DexClassNode>();
        String cur = startType;
        Set<String> seen = new HashSet<String>();
        while (cur != null && !cur.equals(targetAncestor) && seen.add(cur)) {
            DexClassNode node = classMap.get(cur);
            if (node == null || node.superClass == null) return false;
            chain.add(node);
            cur = node.superClass;
        }
        if (!targetAncestor.equals(cur) || chain.isEmpty()) return false;

        // 第一遍只读校验：确认链上没有非平凡同名构造器冲突。
        for (DexClassNode node : chain) {
            DexMethodNode existing = findInit(node, proto);
            if (existing != null
                    && !isTrivialForwardInit(existing, node.superClass, targetAncestor,
                            classMap)) {
                return false;
            }
        }
        // 第二遍自底向上补齐缺失的转发构造器。
        for (DexClassNode node : chain) {
            if (findInit(node, proto) != null) continue;
            Method ctor = new Method(node.className, "<init>", proto);
            Method superCtor = new Method(node.superClass, "<init>", proto);
            int totalRegs = countParamWords(proto.getParameterTypes()) + 1;
            int[] args = new int[totalRegs];
            for (int r = 0; r < totalRegs; r++) args[r] = r;
            Op invokeOp = totalRegs <= 5
                    ? Op.INVOKE_DIRECT : Op.INVOKE_DIRECT_RANGE;
            int access = DexConstants.ACC_PUBLIC
                    | DexConstants.ACC_CONSTRUCTOR
                    | DexConstants.ACC_SYNTHETIC;
            DexCodeVisitor code = node.visitMethod(access, ctor).visitCode();
            code.visitRegister(totalRegs);
            code.visitMethodStmt(invokeOp, args, superCtor);
            code.visitStmt0R(Op.RETURN_VOID);
            code.visitEnd();
        }
        return true;
    }

    private static DexMethodNode findInit(DexClassNode type, Proto proto) {
        if (type.methods == null) return null;
        String desc = proto.getDesc();
        for (DexMethodNode m : type.methods) {
            if ("<init>".equals(m.method.getName())
                    && desc.equals(m.method.getDesc())) {
                return m;
            }
        }
        return null;
    }

    private static boolean isTrivialForwardInit(DexMethodNode method,
                                                String directSuper,
                                                String targetAncestor,
                                                Map<String, DexClassNode> classMap) {
        if (method.codeNode == null || method.codeNode.stmts == null) return false;
        DexStmtNode first = null;
        DexStmtNode second = null;
        for (DexStmtNode s : method.codeNode.stmts) {
            if (s instanceof DexLabelStmtNode) continue;
            if (first == null) first = s;
            else if (second == null) second = s;
            else return false;
        }
        if (first == null || second == null || second.op != Op.RETURN_VOID) {
            return false;
        }
        if (!isInvokeDirect(first.op)) return false;
        MethodStmtNode call = (MethodStmtNode) first;
        if (!"<init>".equals(call.method.getName())
                || !method.method.getDesc().equals(call.method.getDesc())) {
            return false;
        }
        // 目标必须是 directSuper 或 directSuper 到 targetAncestor 链上的祖先，
        // 且所有参数寄存器按序原样转发。
        String owner = call.method.getOwner();
        boolean ownerOk = owner.equals(directSuper)
                || owner.equals(targetAncestor)
                || isStrictAncestor(owner, directSuper, classMap);
        if (!ownerOk) return false;
        int paramRegs = countParamWords(method.method.getParameterTypes()) + 1;
        int baseReg = method.codeNode.totalRegister - paramRegs;
        if (call.args.length != paramRegs) return false;
        for (int k = 0; k < paramRegs; k++) {
            if (call.args[k] != baseReg + k) return false;
        }
        return true;
    }

    private static int countParamWords(String[] paramTypes) {
        int words = 0;
        for (String pt : paramTypes) {
            words += ("J".equals(pt) || "D".equals(pt)) ? 2 : 1;
        }
        return words;
    }
}
