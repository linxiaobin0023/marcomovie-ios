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

    /**
     * 供 LazyDexClassLoader 单类按需转换用的只读层级查询视图，
     * 避免为了恢复一个类的内联构造器而解析整包全部 3,900+ 个类体。
     */
    interface DexHierarchyLookup {
        /** DEX 描述符（如 "Lcom/foo/Bar;"）对应的直接父类描述符；不在 DEX 内返回 null。 */
        String superClassOf(String classDesc);
        /** 该描述符是否为 DEX 内的非接口类。 */
        boolean isDexClass(String classDesc);
        /** 返回该 DEX 类声明的所有构造器原型（可为空列表）。 */
        List<Proto> declaredInitProtos(String classDesc);
        /** 若类在 DEX 中未声明该构造器，或声明的仅是平凡转发构造器，则返回 true。 */
        boolean isMissingOrTrivialInit(String classDesc, Proto proto, String targetAncestor);
    }

    /** 单类构造器恢复（LazyDexClassLoader 路径）：行为与整包 accept 等价。 */
    static void restoreSingleClass(DexClassNode type,
                                   DexHierarchyLookup lookup,
                                   Map<String, Set<Proto>> neededDexCtors) {
        if (type == null) return;
        if (type.fields != null) {
            for (DexFieldNode field : type.fields) {
                if (field.cst instanceof String
                        && !"Ljava/lang/String;".equals(field.field.getType())) {
                    field.cst = null;
                }
            }
        }
        if (type.methods != null) {
            int count = type.methods.size();
            for (int i = 0; i < count; i++) {
                DexMethodNode method = type.methods.get(i);
                if (method.codeNode != null && method.codeNode.stmts != null) {
                    restoreConstructorsLazy(type, method, lookup, neededDexCtors);
                }
            }
        }
        if ((type.access & DexConstants.ACC_INTERFACE) != 0 || type.superClass == null) {
            return;
        }
        // 1. 补齐调用方已登记的缺失构造器（含本类刚刚向自己登记的）。
        Set<Proto> extra = neededDexCtors.get(type.className);
        if (extra != null && !extra.isEmpty()) {
            List<Proto> snapshot;
            synchronized (extra) {
                snapshot = new ArrayList<Proto>(extra);
            }
            for (Proto proto : snapshot) {
                if (findInit(type, proto) == null) {
                    addForwardingInit(type, proto);
                }
            }
        }
        // 1b. 直接继承 java.lang.Enum 的类必须有 (String,int) 构造器链：
        //     枚举常量子类 <init> 直调 Enum.<init>(String,int)，转译时
        //     改写为调直接父类；父类先于子类定义，缺失则 NoSuchMethodError
        //     且事后登记 neededDexCtors 无法补救已 define 的类。
        if ("Ljava/lang/Enum;".equals(type.superClass)) {
            Proto enumProto = new Proto(
                    new String[] {"Ljava/lang/String;", "I"}, "V");
            if (findInit(type, enumProto) == null) {
                addForwardingInit(type, enumProto);
            }
        }
        // 2. R8 剥光所有构造器的类（0 个 <init>）：即使先于调用方加载，也自动沿 DEX
        //    父类链补齐对应纯转发构造器（至少补 ()V 或首个有构造器的 DEX 祖先签名），
        //    确保已定义类不会缺构造器导致 NoSuchMethodError/VerifyError。
        if (!hasAnyInit(type)) {
            Set<String> seenDesc = new HashSet<String>();
            String anc = type.superClass;
            Set<String> visited = new HashSet<String>();
            while (anc != null && visited.add(anc)) {
                if (OBJECT.equals(anc)) {
                    Proto empty = new Proto(new String[0], "V");
                    if (seenDesc.add(empty.getDesc())) {
                        addForwardingInit(type, empty);
                        registerChainForwarding(type.superClass, OBJECT, empty, lookup, neededDexCtors);
                    }
                    break;
                }
                if (!lookup.isDexClass(anc)) {
                    // 父类链进入 host 类（如抽象枚举 merge.z0.h 的父类
                    // java.lang.Enum，王二小 20261221 新 jar 实测）：R8 把
                    // 中间枚举类的构造器整段剥光，子类 <init> 直调
                    // Enum.<init>(String,int)。本类作为父类必然先于子类
                    // 定义，等子类转译时登记 neededDexCtors 已太晚
                    // （类已 define，无法补构造器），必须在此按 host
                    // 父类的真实构造器签名预先补齐转发构造器。
                    for (Proto p : hostInitProtos(anc)) {
                        if (seenDesc.add(p.getDesc())) {
                            addForwardingInit(type, p);
                            registerChainForwarding(type.superClass, anc, p, lookup, neededDexCtors);
                        }
                    }
                    break;
                }
                List<Proto> ancProtos = lookup.declaredInitProtos(anc);
                if (ancProtos != null && !ancProtos.isEmpty()) {
                    for (Proto p : ancProtos) {
                        if (seenDesc.add(p.getDesc())) {
                            addForwardingInit(type, p);
                            registerChainForwarding(type.superClass, anc, p, lookup, neededDexCtors);
                        }
                    }
                    break;
                }
                anc = lookup.superClassOf(anc);
            }
        }
    }

    /**
     * host 类（java.* / android shim）声明的构造器原型列表。
     * 只取非 private 构造器（子类转发调用必须可达，如 Enum 的
     * protected (String,int)）；类加载失败返回空表不抛错。
     */
    private static List<Proto> hostInitProtos(String classDesc) {
        List<Proto> out = new ArrayList<Proto>();
        if (classDesc == null || classDesc.length() < 3
                || classDesc.charAt(0) != 'L'
                || classDesc.charAt(classDesc.length() - 1) != ';') {
            return out;
        }
        try {
            String binary = classDesc.substring(1, classDesc.length() - 1)
                    .replace('/', '.');
            Class<?> clazz = Class.forName(binary, false,
                    CompatibleDexReader.class.getClassLoader());
            for (java.lang.reflect.Constructor<?> ctor
                    : clazz.getDeclaredConstructors()) {
                if (java.lang.reflect.Modifier.isPrivate(ctor.getModifiers())) {
                    continue;
                }
                Class<?>[] params = ctor.getParameterTypes();
                String[] paramDescs = new String[params.length];
                for (int i = 0; i < params.length; i++) {
                    paramDescs[i] = typeDescriptor(params[i]);
                }
                out.add(new Proto(paramDescs, "V"));
            }
        } catch (Throwable ignored) {
            // host 类不可见时保持原行为（不补构造器）。
        }
        return out;
    }

    private static String typeDescriptor(Class<?> type) {
        if (type.isArray()) {
            return "[" + typeDescriptor(type.getComponentType());
        }
        if (!type.isPrimitive()) {
            return "L" + type.getName().replace('.', '/') + ";";
        }
        if (type == boolean.class) return "Z";
        if (type == byte.class) return "B";
        if (type == char.class) return "C";
        if (type == short.class) return "S";
        if (type == int.class) return "I";
        if (type == long.class) return "J";
        if (type == float.class) return "F";
        if (type == double.class) return "D";
        return "V";
    }

    private static boolean hasAnyInit(DexClassNode type) {
        if (type.methods == null) return false;
        for (DexMethodNode m : type.methods) {
            if ("<init>".equals(m.method.getName())) return true;
        }
        return false;
    }

    private static void restoreConstructorsLazy(DexClassNode ownerClass,
                                                DexMethodNode method,
                                                DexHierarchyLookup lookup,
                                                Map<String, Set<Proto>> neededDexCtors) {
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
                                && isStrictAncestorLazy(calledOwner, allocType, lookup)
                                && ensureChainingChainLazy(allocType, calledOwner,
                                        call.method.getProto(), lookup, neededDexCtors)) {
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
                                && isStrictAncestorLazy(calledOwner, directSuper, lookup)
                                && ensureChainingChainLazy(directSuper, calledOwner,
                                        call.method.getProto(), lookup, neededDexCtors)) {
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

    static boolean isStrictAncestorLazy(String ancestor, String child,
                                        DexHierarchyLookup lookup) {
        if (ancestor == null || child == null || ancestor.equals(child)) {
            return false;
        }
        String cur = child;
        Set<String> seen = new HashSet<String>();
        while (cur != null && seen.add(cur)) {
            if (!lookup.isDexClass(cur)) return false;
            String sup = lookup.superClassOf(cur);
            if (ancestor.equals(sup)) return true;
            if (OBJECT.equals(ancestor) && sup != null && !lookup.isDexClass(sup)) {
                return false;
            }
            cur = sup;
        }
        return false;
    }

    private static boolean ensureChainingChainLazy(String startType,
                                                   String targetAncestor,
                                                   Proto proto,
                                                   DexHierarchyLookup lookup,
                                                   Map<String, Set<Proto>> neededDexCtors) {
        List<String> chain = new ArrayList<String>();
        String cur = startType;
        Set<String> seen = new HashSet<String>();
        while (cur != null && !cur.equals(targetAncestor) && seen.add(cur)) {
            if (!lookup.isDexClass(cur)) return false;
            String sup = lookup.superClassOf(cur);
            if (sup == null) return false;
            chain.add(cur);
            cur = sup;
        }
        if (!targetAncestor.equals(cur) || chain.isEmpty()) return false;

        for (String cls : chain) {
            if (!lookup.isMissingOrTrivialInit(cls, proto, targetAncestor)) {
                return false;
            }
        }
        for (String cls : chain) {
            recordNeededDexCtor(neededDexCtors, cls, proto);
        }
        return true;
    }

    private static void registerChainForwarding(String startType,
                                                String targetAncestor,
                                                Proto proto,
                                                DexHierarchyLookup lookup,
                                                Map<String, Set<Proto>> neededDexCtors) {
        String cur = startType;
        Set<String> seen = new HashSet<String>();
        while (cur != null && !cur.equals(targetAncestor) && seen.add(cur)) {
            if (!lookup.isDexClass(cur)) break;
            recordNeededDexCtor(neededDexCtors, cur, proto);
            cur = lookup.superClassOf(cur);
        }
    }

    private static void recordNeededDexCtor(Map<String, Set<Proto>> neededDexCtors,
                                            String classDesc,
                                            Proto proto) {
        Set<Proto> set = neededDexCtors.get(classDesc);
        if (set == null) {
            Set<Proto> created = new HashSet<Proto>();
            Set<Proto> raced = neededDexCtors.putIfAbsent(classDesc, created);
            set = raced != null ? raced : created;
        }
        synchronized (set) {
            for (Proto existing : set) {
                if (existing.getDesc().equals(proto.getDesc())) return;
            }
            set.add(proto);
        }
    }

    static void addForwardingInit(DexClassNode node, Proto proto) {
        if (node.superClass == null || findInit(node, proto) != null) return;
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

    static boolean isTrivialForwardInitLazy(DexMethodNode method,
                                            String directSuper,
                                            String targetAncestor,
                                            DexHierarchyLookup lookup) {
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
        String owner = call.method.getOwner();
        boolean ownerOk = owner.equals(directSuper)
                || owner.equals(targetAncestor)
                || isStrictAncestorLazy(owner, directSuper, lookup);
        if (!ownerOk) return false;
        int paramRegs = countParamWords(method.method.getParameterTypes()) + 1;
        int baseReg = method.codeNode.totalRegister - paramRegs;
        if (call.args.length != paramRegs) return false;
        for (int k = 0; k < paramRegs; k++) {
            if (call.args[k] != baseReg + k) return false;
        }
        return true;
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
