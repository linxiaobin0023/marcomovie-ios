package com.marcomovie.host;

import com.googlecode.d2j.DexConstants;
import com.googlecode.d2j.dex.ClassVisitorFactory;
import com.googlecode.d2j.dex.Dex2Asm;
import com.googlecode.d2j.dex.DexExceptionHandler;
import com.googlecode.d2j.dex.ExDex2Asm;
import com.googlecode.d2j.node.DexAnnotationNode;
import com.googlecode.d2j.node.DexClassNode;
import com.googlecode.d2j.node.DexFieldNode;
import com.googlecode.d2j.node.DexFileNode;
import com.googlecode.d2j.node.DexMethodNode;
import com.googlecode.d2j.reader.DexFileReader;

import org.objectweb.asm.ClassReader;
import org.objectweb.asm.ClassVisitor;
import org.objectweb.asm.ClassWriter;
import org.objectweb.asm.MethodVisitor;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.tree.AbstractInsnNode;
import org.objectweb.asm.tree.ClassNode;
import org.objectweb.asm.tree.FieldInsnNode;
import org.objectweb.asm.tree.FieldNode;
import org.objectweb.asm.tree.InsnList;
import org.objectweb.asm.tree.InsnNode;
import org.objectweb.asm.tree.LabelNode;
import org.objectweb.asm.tree.TryCatchBlockNode;
import org.objectweb.asm.tree.MethodInsnNode;
import org.objectweb.asm.tree.MethodNode;
import org.objectweb.asm.tree.TypeInsnNode;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.nio.file.Files;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.jar.JarEntry;
import java.util.jar.JarFile;
import java.util.jar.JarOutputStream;
import java.util.zip.ZipEntry;

/**
 * dex → class jar 转换核心（SpiderHost.convertDex 与 dalvik.system
 * DexClassLoader shim 共用）。
 *
 * 输入形态：
 *   - CSP jar（zip，根目录 classes*.dex + 可选 assets/）
 *   - 裸 .dex 文件（插件运行时释放/解密出的 dex，DexClassLoader 路径）
 * 输出：dex2jar 转 class + ASM 修复后的 jar，assets/ 原样拷贝
 * （AssetManager classpath 回退）。
 *
 * ASM 修复遍（两遍式：先收全部类字节建层级表，再逐类重写）：
 *   1. COMPUTE_FRAMES 栈帧重算——getCommonSuperClass 必须用插件类
 *      层级表回答，插件类不在 host classpath 上，ASM 默认实现加载
 *      失败回退 Object 会把帧类型拓宽，putfield/invokespecial 处
 *      VerifyError（王二小 merge/* 大批站实测，2026-12-19）。
 *   2. Android→OpenJDK 算法名字面量改写（PKCS7→PKCS5、/None/→/ECB/）。
 *   3. TypeToken 直接实例化修复：R8 把匿名子类内联成
 *      `new TypeToken()`（含 shaded Gson），运行时构造器抛
 *      "Must only create direct subclasses of TypeToken"。按调用点
 *      后续 putfield 的字段泛型签名推断目标类型，合成带 Signature
 *      的直接子类并改写 NEW/<init> 指向它；推断不出时合成
 *      TypeToken<Object> 子类至少不抛。
 *   5. 递归栈深守卫：调用图 SCC（自递归/互递归环）内方法注入
 *      StackGuard.enter/exit，深度超限抛可捕获 StackOverflowError
 *      隔离该站，防原生栈打穿 SIGABRT（AiNew merge.y3.m.c）。
 *   4. 网络硬超时改写：OkHttpClient.Builder.build() 与
 *      URL.openConnection() 转 host guard 注入 callTimeout/连接读
 *      超时，防单站 invoke 无限卡死堵住串行队列。
 */
public final class DexConvert {

    /**
     * 按需单类落盘缓存版本；改写规则升级时递增自动失效旧 .class 缓存。
     * v11-lazy4: 跨类构造器需求持久化（needed-ctors.txt）+ 缓存命中
     * 校验。旧缓存条目可能已毒化（无登记上下文转译、缺转发构造器，
     * 王二小 merge.q0.d 实测重启 NoSuchMethodError），必须整体失效；
     * 新机制保证重转后需求落盘、重启命中校验不再复发。
     */
    static final String LAZY_CACHE_VERSION = "v11-lazy4";

    private DexConvert() { }

    /** 异常安全且零磁盘 zipfs 开销的 ExDex2Asm 适配器（全量与单类共用）。 */
    static final class InMemoryDex2Asm extends ExDex2Asm {
        InMemoryDex2Asm() {
            super(METHOD_ERROR_HANDLER);
        }

        static Object collectClzInfoOpaque(DexFileNode dfn) {
            return collectClzInfo(dfn);
        }

        @SuppressWarnings("unchecked")
        void convertClassWithOpaqueClzMap(int dexVersion,
                                          DexClassNode dcn,
                                          ClassVisitorFactory cvf,
                                          Object clzMap) {
            convertClass(dexVersion, dcn, cvf, (Map<String, Clz>) clzMap);
        }
    }

    static final DexExceptionHandler METHOD_ERROR_HANDLER = new DexExceptionHandler() {
        @Override public void handleFileException(Exception e) {
            System.err.println("W/DexConvert: dex 文件级异常: " + e);
        }

        @Override public void handleMethodTranslateException(
                com.googlecode.d2j.Method method,
                DexMethodNode methodNode,
                MethodVisitor mv,
                Exception e) {
            // 生成合法抛出异常体，避免空方法在 COMPUTE_FRAMES 阶段失败。
            mv.visitCode();
            mv.visitTypeInsn(Opcodes.NEW, "java/lang/RuntimeException");
            mv.visitInsn(Opcodes.DUP);
            mv.visitLdcInsn("d2j translate failed: " + (e == null ? "?" : e.toString()));
            mv.visitMethodInsn(Opcodes.INVOKESPECIAL,
                    "java/lang/RuntimeException", "<init>", "(Ljava/lang/String;)V", false);
            mv.visitInsn(Opcodes.ATHROW);
            mv.visitMaxs(3, 1);
            mv.visitEnd();
        }
    };

    /** 转换统计。 */
    public static final class Stats {
        public int dexCount;
        public int classCount;
        public int conflictCount;
        public int assetCount;
        public int synthesizedTypeTokens;
        public int synthesizedConstructors;
        public int stackGuardedMethods;
    }

    /**
     * 转换 input（jar 或裸 dex）到 outputJar。
     * dexEntries 非空时只转指定条目（jar 形态）；为空自动探查。
     */
    public static Stats convert(File input, List<String> dexEntries,
                                File outputJar) throws Exception {
        if (!input.isFile()) {
            throw new IllegalArgumentException("convertDex: 输入不存在: " + input);
        }
        File parent = outputJar.getParentFile();
        if (parent != null && !parent.exists()) parent.mkdirs();
        Stats stats = new Stats();
        // 第一遍：零临时 zip 文件，dex2jar 直接在内存输出 ASM ClassNode（同名先到先得）+ assets。
        Map<String, ClassNode> nodes = new LinkedHashMap<String, ClassNode>();
        Map<String, byte[]> assets = new LinkedHashMap<String, byte[]>();
        if (isRawDex(input)) {
            byte[] dexBytes = readAll(new FileInputStream(input));
            collectOneDexInMemory(dexBytes, nodes, stats);
        } else {
            collectJar(input, dexEntries, nodes, assets, stats);
        }
        Hierarchy hierarchy = new Hierarchy(nodes.values());
        Map<String, byte[]> synthesized = new LinkedHashMap<String, byte[]>();
        // 需要合成的构造器：类名 → 描述符集合（dex2jar 丢 <init> 修复）。
        Map<String, Set<String>> neededCtors =
                new HashMap<String, Set<String>>();
        for (ClassNode node : nodes.values()) {
            if (node == null) continue;
            fixInterfaceCompatibility(node);
            rewriteKnownNativeClasses(node);
            rewriteTypeTokenNews(node, hierarchy, synthesized);
            rewriteNetworkCalls(node);
            rewriteNewObject(node, hierarchy, synthesized, neededCtors);
            rewriteWrongInit(node, hierarchy, neededCtors);
            rewriteSuperInit(node, hierarchy, neededCtors);
            collectMissingCtors(node, hierarchy, neededCtors);
        }
        synthesizeConstructors(nodes, hierarchy, neededCtors);
        stats.stackGuardedMethods = injectStackGuards(nodes);
        File tmpOut = new File(parent, outputJar.getName() + ".tmp");
        JarOutputStream jos = new JarOutputStream(new FileOutputStream(tmpOut));
        try {
            for (Map.Entry<String, ClassNode> e : nodes.entrySet()) {
                if (e.getValue() == null) continue;
                byte[] fixed = writeClass(e.getValue(), hierarchy);
                jos.putNextEntry(new JarEntry(e.getKey()));
                jos.write(fixed);
                jos.closeEntry();
                stats.classCount++;
            }
            for (Map.Entry<String, byte[]> e : synthesized.entrySet()) {
                jos.putNextEntry(new JarEntry(e.getKey() + ".class"));
                jos.write(e.getValue());
                jos.closeEntry();
                stats.synthesizedTypeTokens++;
            }
            for (Map.Entry<String, byte[]> e : assets.entrySet()) {
                jos.putNextEntry(new JarEntry(e.getKey()));
                jos.write(e.getValue());
                jos.closeEntry();
                stats.assetCount++;
            }
        } finally {
            jos.close();
        }
        try {
            Files.move(tmpOut.toPath(), outputJar.toPath(),
                    java.nio.file.StandardCopyOption.REPLACE_EXISTING,
                    java.nio.file.StandardCopyOption.ATOMIC_MOVE);
        } catch (Exception atomicFailed) {
            Files.move(tmpOut.toPath(), outputJar.toPath(),
                    java.nio.file.StandardCopyOption.REPLACE_EXISTING);
        }
        return stats;
    }

    /** 裸 dex 判定：文件头 "dex\n" 魔数。 */
    public static boolean isRawDex(File file) {
        InputStream in = null;
        try {
            in = new FileInputStream(file);
            byte[] magic = new byte[4];
            int read = in.read(magic);
            return read == 4 && magic[0] == 'd' && magic[1] == 'e'
                    && magic[2] == 'x' && magic[3] == '\n';
        } catch (Exception e) {
            return false;
        } finally {
            if (in != null) try { in.close(); } catch (Exception ignored) { }
        }
    }

    private static void collectJar(File jarFile, List<String> dexEntries,
                                   Map<String, ClassNode> nodes,
                                   Map<String, byte[]> assets, Stats stats)
            throws Exception {
        JarFile jar = new JarFile(jarFile);
        try {
            if (dexEntries == null || dexEntries.isEmpty()) {
                dexEntries = new ArrayList<String>();
                java.util.Enumeration<JarEntry> e = jar.entries();
                while (e.hasMoreElements()) {
                    String name = e.nextElement().getName();
                    if (name.matches("classes[0-9]*\\.dex")) {
                        dexEntries.add(name);
                    }
                }
                Collections.sort(dexEntries);
            }
            if (dexEntries.isEmpty()) {
                throw new IllegalArgumentException(
                        "convertDex: jar 内无 dex 条目（非 CSP jar？）: " + jarFile);
            }
            for (String dexName : dexEntries) {
                ZipEntry dexEntry = jar.getEntry(dexName);
                if (dexEntry == null) {
                    throw new IllegalArgumentException(
                            "convertDex: dex 条目不存在: " + dexName);
                }
                byte[] dexBytes = readAll(jar.getInputStream(dexEntry));
                collectOneDexInMemory(dexBytes, nodes, stats);
            }
            java.util.Enumeration<JarEntry> e = jar.entries();
            while (e.hasMoreElements()) {
                JarEntry entry = e.nextElement();
                String name = entry.getName();
                if (entry.isDirectory() || !name.startsWith("assets/")
                        || assets.containsKey(name)) {
                    continue;
                }
                assets.put(name, readAll(jar.getInputStream(entry)));
            }
        } finally {
            jar.close();
        }
    }

    /** 零临时 zipfs：直接将 DEX 转成内存 ASM ClassNode，省去整包 zip 读写与二次 ClassReader 解析。 */
    private static void collectOneDexInMemory(byte[] dexBytes,
                                              final Map<String, ClassNode> nodes,
                                              final Stats stats) throws Exception {
        DexFileNode dfn = new DexFileNode();
        new CompatibleDexReader(dexBytes).accept(dfn, DexFileReader.IGNORE_READ_EXCEPTION);
        stats.dexCount++;
        new InMemoryDex2Asm().convertDex(dfn, new ClassVisitorFactory() {
            @Override public ClassVisitor create(String name) {
                String entryName = name + ".class";
                if (nodes.containsKey(entryName)) {
                    stats.conflictCount++;
                    return null;
                }
                ClassNode cn = new ClassNode(Opcodes.ASM9);
                nodes.put(entryName, cn);
                return cn;
            }
        });
    }

    /** 轻量方法签名（供 LazyDexClassLoader 头文件扫描合成抽象类实现用）。 */
    static final class MethodSig {
        final int access;
        final String name;
        final String desc;
        MethodSig(int access, String name, String desc) {
            this.access = access;
            this.name = name;
            this.desc = desc;
        }
    }

    /**
     * 插件类层级（类名 → 父类/接口）+ 字段泛型签名 + TypeToken 类集合。
     * 同时支持全量 ClassNode 构造（convertDex）与头文件轻量构造（LazyDexClassLoader）。
     */
    static final class Hierarchy {
        final Map<String, String> superOf = new HashMap<String, String>();
        final Map<String, List<String>> interfacesOf =
                new HashMap<String, List<String>>();
        /** "owner.name:desc" → 字段 Signature（泛型）。 */
        final Map<String, String> fieldSignatures =
                new HashMap<String, String>();
        /** TypeToken 本体类（含 shaded）：构造器含 direct subclasses 检查。 */
        final Set<String> typeTokenClasses = new HashSet<String>();
        private final Map<String, Boolean> hostKnown =
                new HashMap<String, Boolean>();

        /** 类节点表（全量模式填充）。 */
        final Map<String, ClassNode> nodesByName =
                new HashMap<String, ClassNode>();
        /** 全部插件类名集合（全量与按需模式均填充）。 */
        final Set<String> knownPluginClasses = new HashSet<String>();
        /** 类访问标志（ACC_INTERFACE / ACC_ABSTRACT 等）。 */
        final Map<String, Integer> accessOf = new HashMap<String, Integer>();
        /** 头文件模式下各插件类的方法签名表（供抽象子类合成用）。 */
        final Map<String, List<MethodSig>> headerMethods =
                new HashMap<String, List<MethodSig>>();
        /** 已有构造器："类名 描述符"。 */
        final Set<String> existingCtors =
                Collections.newSetFromMap(new java.util.concurrent.ConcurrentHashMap<String, Boolean>());

        Hierarchy(java.util.Collection<ClassNode> nodes) {
            for (ClassNode node : nodes) {
                if (node == null) continue;
                String name = node.name;
                nodesByName.put(name, node);
                knownPluginClasses.add(name);
                accessOf.put(name, Integer.valueOf(node.access));
                superOf.put(name, node.superName);
                List<String> ifaces = new ArrayList<String>();
                if (node.interfaces != null) ifaces.addAll(node.interfaces);
                interfacesOf.put(name, ifaces);
                for (FieldNode field : node.fields) {
                    if (field.signature != null) {
                        fieldSignatures.put(
                                name + "." + field.name + ":" + field.desc,
                                field.signature);
                    }
                }
                for (MethodNode method : node.methods) {
                    if ("<init>".equals(method.name)) {
                        existingCtors.add(name + " " + method.desc);
                    }
                    if (!"<init>".equals(method.name)
                            || method.instructions == null) continue;
                    for (AbstractInsnNode insn
                            : method.instructions.toArray()) {
                        if (insn instanceof org.objectweb.asm.tree.LdcInsnNode) {
                            Object v = ((org.objectweb.asm.tree.LdcInsnNode)
                                    insn).cst;
                            if (v instanceof String && ((String) v).contains(
                                    "Must only create direct"
                                            + " subclasses of TypeToken")) {
                                typeTokenClasses.add(name);
                            }
                        }
                    }
                }
            }
            typeTokenClasses.add("com/google/gson/reflect/TypeToken");
        }

        /** 按需模式构造函数：仅从 SKIP_CODE 头文件 DexFileNode 构建完整继承/签名/构造器图。 */
        Hierarchy() {
            typeTokenClasses.add("com/google/gson/reflect/TypeToken");
        }

        void addDexHeaderClass(DexClassNode dcn) {
            String name = dexDescToInternal(dcn.className);
            if (name == null || !knownPluginClasses.add(name)) return;
            accessOf.put(name, Integer.valueOf(dcn.access));
            superOf.put(name, dexDescToInternal(dcn.superClass));
            List<String> ifaces = new ArrayList<String>();
            if (dcn.interfaceNames != null) {
                for (String itf : dcn.interfaceNames) {
                    String internal = dexDescToInternal(itf);
                    if (internal != null) ifaces.add(internal);
                }
            }
            interfacesOf.put(name, ifaces);
            if (dcn.fields != null) {
                for (DexFieldNode f : dcn.fields) {
                    String sig = extractDexSignature(f.anns);
                    if (sig != null) {
                        fieldSignatures.put(
                                name + "." + f.field.getName() + ":" + f.field.getType(),
                                sig);
                    }
                }
            }
            if (dcn.methods != null) {
                List<MethodSig> sigs = new ArrayList<MethodSig>(dcn.methods.size());
                for (DexMethodNode m : dcn.methods) {
                    String mName = m.method.getName();
                    String mDesc = m.method.getDesc();
                    if ("<init>".equals(mName)) {
                        existingCtors.add(name + " " + mDesc);
                    }
                    sigs.add(new MethodSig(m.access, mName, mDesc));
                }
                headerMethods.put(name, sigs);
            }
        }

        boolean isPluginClass(String internalName) {
            return internalName != null && knownPluginClasses.contains(internalName);
        }

        int classAccess(String internalName) {
            Integer acc = accessOf.get(internalName);
            return acc != null ? acc.intValue() : 0;
        }

        static String dexDescToInternal(String desc) {
            if (desc == null || desc.isEmpty()) return null;
            if (desc.startsWith("L") && desc.endsWith(";") && desc.length() > 2) {
                return desc.substring(1, desc.length() - 1);
            }
            return desc;
        }

        private static String extractDexSignature(List<DexAnnotationNode> anns) {
            if (anns == null) return null;
            for (DexAnnotationNode ann : anns) {
                if (!"Ldalvik/annotation/Signature;".equals(ann.type) || ann.items == null) {
                    continue;
                }
                for (DexAnnotationNode.Item item : ann.items) {
                    if (!"value".equals(item.name) || item.value == null) continue;
                    if (item.value instanceof Object[]) {
                        Object[] arr = (Object[]) item.value;
                        StringBuilder sb = new StringBuilder();
                        for (Object o : arr) {
                            if (o != null) sb.append(o);
                        }
                        if (sb.length() > 0) return sb.toString();
                    } else if (item.value instanceof String) {
                        return (String) item.value;
                    }
                }
            }
            return null;
        }

        /** host 类层级反射补录（插件类已在表内，不走反射加载）。 */
        private synchronized void ensureHost(String name) {
            if (superOf.containsKey(name) || hostKnown.containsKey(name)) return;
            hostKnown.put(name, Boolean.TRUE);
            try {
                Class<?> clazz = Class.forName(name.replace('/', '.'),
                        false, DexConvert.class.getClassLoader());
                Class<?> sup = clazz.getSuperclass();
                superOf.put(name, sup == null ? null
                        : sup.getName().replace('.', '/'));
                List<String> ifaces = new ArrayList<String>();
                for (Class<?> iface : clazz.getInterfaces()) {
                    ifaces.add(iface.getName().replace('.', '/'));
                }
                interfacesOf.put(name, ifaces);
            } catch (Throwable t) {
                superOf.put(name, "java/lang/Object");
                interfacesOf.put(name, Collections.<String>emptyList());
            }
        }

        /** source 是否可赋值给 target（类/接口传递闭包）。 */
        boolean isAssignable(String target, String source) {
            if (target == null || source == null) return false;
            if (target.equals(source)) return true;
            if ("java/lang/Object".equals(target)) return true;
            Set<String> seen = new HashSet<String>();
            List<String> stack = new ArrayList<String>();
            stack.add(source);
            while (!stack.isEmpty()) {
                String current = stack.remove(stack.size() - 1);
                if (!seen.add(current)) continue;
                ensureHost(current);
                String sup = superOf.get(current);
                if (target.equals(sup)) return true;
                if (sup != null) stack.add(sup);
                List<String> ifaces = interfacesOf.get(current);
                if (ifaces != null) {
                    for (String iface : ifaces) {
                        if (target.equals(iface)) return true;
                        stack.add(iface);
                    }
                }
            }
            return false;
        }

        String commonSuperClass(String type1, String type2) {
            if (type1.equals(type2)) return type1;
            if (isAssignable(type1, type2)) return type1;
            if (isAssignable(type2, type1)) return type2;
            // 沿 type1 父链找第一个能装 type2 的祖先，反之亦然。
            String current = type1;
            Set<String> seen = new HashSet<String>();
            while (current != null && seen.add(current)) {
                ensureHost(current);
                current = superOf.get(current);
                if (current != null && isAssignable(current, type2)) {
                    return current;
                }
            }
            current = type2;
            seen.clear();
            while (current != null && seen.add(current)) {
                ensureHost(current);
                current = superOf.get(current);
                if (current != null && isAssignable(current, type1)) {
                    return current;
                }
            }
            // 共同接口（如 try/catch 两分支都实现同一接口）作帧类型，
            // 否则拓宽 Object 后 putstatic/putfield 验证失败。
            Set<String> ifaces1 = allInterfaces(type1);
            for (String iface : allInterfaces(type2)) {
                if (ifaces1.contains(iface)) return iface;
            }
            return "java/lang/Object";
        }
        /** 类型传递闭包内的全部接口。 */
        Set<String> allInterfaces(String type) {
            Set<String> result = new java.util.LinkedHashSet<String>();
            List<String> stack = new ArrayList<String>();
            Set<String> seen = new HashSet<String>();
            stack.add(type);
            while (!stack.isEmpty()) {
                String current = stack.remove(stack.size() - 1);
                if (current == null || !seen.add(current)) continue;
                ensureHost(current);
                List<String> ifaces = interfacesOf.get(current);
                if (ifaces != null) {
                    for (String iface : ifaces) {
                        result.add(iface);
                        stack.add(iface);
                    }
                }
                String sup = superOf.get(current);
                if (sup != null) stack.add(sup);
            }
            return result;
        }

    }


    // ---- 单类 ASM 修复 ----

    static byte[] writeClass(ClassNode node, final Hierarchy hierarchy) {
        ClassWriter writer = new ClassWriter(ClassWriter.COMPUTE_FRAMES) {
            @Override protected String getCommonSuperClass(String type1,
                                                           String type2) {
                try {
                    return hierarchy.commonSuperClass(type1, type2);
                } catch (Throwable t) {
                    return "java/lang/Object";
                }
            }
        };
        ClassVisitor visitor = new ClassVisitor(Opcodes.ASM9, writer) {
            @Override public MethodVisitor visitMethod(
                    int access, String name, String descriptor,
                    String signature, String[] exceptions) {
                MethodVisitor mv = super.visitMethod(
                        access, name, descriptor, signature, exceptions);
                if (mv == null) return null;
                return new MethodVisitor(Opcodes.ASM9, mv) {
                    @Override public void visitLdcInsn(Object value) {
                        if (value instanceof String) {
                            value = rewriteAlgorithmName((String) value);
                        }
                        super.visitLdcInsn(value);
                    }

                    @Override public void visitMethodInsn(int opcode, String owner, String name,
                                                          String descriptor, boolean isInterface) {
                        // 算法名可能运行时拼接（Codex 269c299 CipherCompat）：
                        // 只转发单参 Cipher.getInstance，保留指定 provider 重载。
                        if (opcode == Opcodes.INVOKESTATIC && "javax/crypto/Cipher".equals(owner)
                                && "getInstance".equals(name)
                                && "(Ljava/lang/String;)Ljavax/crypto/Cipher;".equals(descriptor)) {
                            owner = "com/marcomovie/host/CipherCompat";
                        }
                        super.visitMethodInsn(opcode, owner, name, descriptor, isInterface);
                    }
                };
            }
        };
        try {
            node.accept(visitor);
            return writer.toByteArray();
        } catch (Throwable t) {
            // 个别类帧合并触发 ASM 内部异常：回退保留 dex2jar 原帧
            // 写出，至少不让整包转换失败（该类可能 VerifyError，
            // 但只影响用到它的站）。
            System.err.println("W/DexConvert: COMPUTE_FRAMES 失败回退 "
                    + node.name + ": " + t);
            ClassWriter fallback = new ClassWriter(
                    ClassWriter.COMPUTE_MAXS);
            // 回退路径同样过 visitor，保留算法名/CipherCompat 改写。
            ClassVisitor fallbackVisitor = new ClassVisitor(Opcodes.ASM9, fallback) {
                @Override public MethodVisitor visitMethod(
                        int access, String name, String descriptor,
                        String signature, String[] exceptions) {
                    MethodVisitor mv = super.visitMethod(access, name, descriptor, signature, exceptions);
                    if (mv == null) return null;
                    return new MethodVisitor(Opcodes.ASM9, mv) {
                        @Override public void visitLdcInsn(Object value) {
                            if (value instanceof String) value = rewriteAlgorithmName((String) value);
                            super.visitLdcInsn(value);
                        }
                        @Override public void visitMethodInsn(int opcode, String owner, String name,
                                                              String descriptor, boolean isInterface) {
                            if (opcode == Opcodes.INVOKESTATIC && "javax/crypto/Cipher".equals(owner)
                                    && "getInstance".equals(name)
                                    && "(Ljava/lang/String;)Ljavax/crypto/Cipher;".equals(descriptor)) {
                                owner = "com/marcomovie/host/CipherCompat";
                            }
                            super.visitMethodInsn(opcode, owner, name, descriptor, isInterface);
                        }
                    };
                }
            };
            node.accept(fallbackVisitor);
            return fallback.toByteArray();
        }
    }

    /** 单类按需 ASM 改写与写出入口（供 LazyDexClassLoader 调用）。 */
    static byte[] rewriteSingleClass(ClassNode node,
                                     Hierarchy hierarchy,
                                     Map<String, byte[]> synthesized,
                                     Map<String, Set<String>> neededCtors) {
        fixInterfaceCompatibility(node);
        rewriteKnownNativeClasses(node);
        rewriteTypeTokenNews(node, hierarchy, synthesized);
        rewriteNetworkCalls(node);
        rewriteNewObject(node, hierarchy, synthesized, neededCtors);
        rewriteWrongInit(node, hierarchy, neededCtors);
        rewriteSuperInit(node, hierarchy, neededCtors);
        collectMissingCtors(node, hierarchy, neededCtors);
        synthesizeConstructorsForNode(node, hierarchy, neededCtors);
        injectStackGuardsSingleClass(node);
        return writeClass(node, hierarchy);
    }

    /** 兼容旧调用（单类无层级表时退化为原行为）。 */
    static byte[] fixFrames(byte[] classBytes) {
        ClassNode node = new ClassNode();
        new ClassReader(classBytes).accept(node, ClassReader.EXPAND_FRAMES);
        List<ClassNode> single = new ArrayList<ClassNode>();
        single.add(node);
        return writeClass(node, new Hierarchy(single));
    }

    /**
     * `new TypeToken()` 直接实例化 → 合成带泛型 Signature 的直接子类。
     * 目标类型推断顺序：同方法后续 putfield 字段签名 → checkcast
     * 原始类型 → Object。合成类按 (TypeToken类+目标签名) 去重，
     * 命名挂在调用类下（同包，包私有构造器可达）。
     */
    private static void rewriteTypeTokenNews(ClassNode node,
                                             Hierarchy hierarchy,
                                             Map<String, byte[]> synthesized) {
        if (hierarchy.typeTokenClasses.contains(node.name)) return;
        int counter = 0;
        for (MethodNode method : node.methods) {
            AbstractInsnNode[] insns = method.instructions.toArray();
            for (int i = 0; i < insns.length; i++) {
                if (!(insns[i] instanceof TypeInsnNode)) continue;
                TypeInsnNode typeInsn = (TypeInsnNode) insns[i];
                if (typeInsn.getOpcode() != Opcodes.NEW
                        || !hierarchy.typeTokenClasses.contains(typeInsn.desc)) {
                    continue;
                }
                // 紧跟 DUP + INVOKESPECIAL <init>()V 才改写（构造器形态）。
                MethodInsnNode initCall = null;
                for (int j = i + 1; j < Math.min(insns.length, i + 4); j++) {
                    if (insns[j] instanceof MethodInsnNode) {
                        MethodInsnNode m = (MethodInsnNode) insns[j];
                        if (m.getOpcode() == Opcodes.INVOKESPECIAL
                                && "<init>".equals(m.name)
                                && "()V".equals(m.desc)
                                && m.owner.equals(typeInsn.desc)) {
                            initCall = m;
                        }
                        break;
                    }
                }
                if (initCall == null) continue;
                String target = inferTypeTokenTarget(insns, i, hierarchy);
                String synthName = node.name + "$mmTypeToken" + (counter++);
                // 同一调用类多处同目标可复用，但命名按序号最简单可靠；
                // 类体积几百字节，数量级为个位数。
                synthesized.put(synthName,
                        synthesizeTypeTokenSubclass(synthName,
                                typeInsn.desc, target));
                typeInsn.desc = synthName;
                initCall.owner = synthName;
            }
        }
    }

    /** 从 NEW 之后指令推断目标泛型签名（字段签名优先）。 */
    private static String inferTypeTokenTarget(AbstractInsnNode[] insns,
                                               int from,
                                               Hierarchy hierarchy) {
        String checkcast = null;
        for (int j = from + 1; j < insns.length; j++) {
            if (insns[j] instanceof TypeInsnNode
                    && insns[j].getOpcode() == Opcodes.CHECKCAST) {
                checkcast = ((TypeInsnNode) insns[j]).desc;
            }
            if (insns[j] instanceof FieldInsnNode
                    && insns[j].getOpcode() == Opcodes.PUTFIELD) {
                FieldInsnNode field = (FieldInsnNode) insns[j];
                String signature = hierarchy.fieldSignatures.get(
                        field.owner + "." + field.name + ":" + field.desc);
                if (signature != null && signature.startsWith("L")) {
                    // 目标字段本身是 TypeToken<X> 时取内层 X。
                    int lt = signature.indexOf('<');
                    if (lt > 0 && signature.endsWith(">;")
                            && hierarchy.typeTokenClasses.contains(
                                    signature.substring(1, lt))) {
                        return signature.substring(lt + 1,
                                signature.length() - 2);
                    }
                    return signature;
                }
                if (field.desc.startsWith("L")) return field.desc;
            }
            // 跨到下一条 NEW TypeToken 说明本处无赋值目标，停。
            if (insns[j] instanceof TypeInsnNode
                    && insns[j].getOpcode() == Opcodes.NEW
                    && hierarchy.typeTokenClasses.contains(
                            ((TypeInsnNode) insns[j]).desc)) {
                break;
            }
        }
        if (checkcast != null && !checkcast.startsWith("[")) {
            return "L" + checkcast + ";";
        }
        return "Ljava/lang/Object;";
    }

    private static byte[] synthesizeTypeTokenSubclass(String name,
                                                      String typeTokenClass,
                                                      String targetSignature) {
        ClassWriter cw = new ClassWriter(0);
        cw.visit(Opcodes.V1_8, Opcodes.ACC_PUBLIC | Opcodes.ACC_SUPER,
                name, "L" + typeTokenClass + "<" + targetSignature + ">;",
                typeTokenClass, null);
        MethodVisitor mv = cw.visitMethod(Opcodes.ACC_PUBLIC, "<init>",
                "()V", null, null);
        mv.visitCode();
        mv.visitVarInsn(Opcodes.ALOAD, 0);
        mv.visitMethodInsn(Opcodes.INVOKESPECIAL, typeTokenClass,
                "<init>", "()V", false);
        mv.visitInsn(Opcodes.RETURN);
        mv.visitMaxs(1, 1);
        mv.visitEnd();
        cw.visitEnd();
        return cw.toByteArray();
    }

    /**
     * 网络调用硬超时改写（防单站 invoke 卡死）：
     * OkHttpClient.Builder.build() → OkHttpGuard.build(builder)
     * URL.openConnection() → OkHttpGuard.openConnection(url)
     * URL.openConnection(Proxy) → OkHttpGuard.openConnection(url, proxy)
     */
    private static void rewriteNetworkCalls(ClassNode node) {
        for (MethodNode method : node.methods) {
            for (AbstractInsnNode insn : method.instructions.toArray()) {
                if (!(insn instanceof MethodInsnNode)) continue;
                MethodInsnNode m = (MethodInsnNode) insn;
                if ("okhttp3/OkHttpClient$Builder".equals(m.owner)
                        && "build".equals(m.name)
                        && "()Lokhttp3/OkHttpClient;".equals(m.desc)) {
                    m.setOpcode(Opcodes.INVOKESTATIC);
                    m.owner = "com/marcomovie/host/OkHttpGuard";
                    m.desc = "(Lokhttp3/OkHttpClient$Builder;)"
                            + "Lokhttp3/OkHttpClient;";
                    m.itf = false;
                } else if ("java/net/URL".equals(m.owner)
                        && "openConnection".equals(m.name)
                        && "()Ljava/net/URLConnection;".equals(m.desc)) {
                    m.setOpcode(Opcodes.INVOKESTATIC);
                    m.owner = "com/marcomovie/host/OkHttpGuard";
                    m.desc = "(Ljava/net/URL;)Ljava/net/URLConnection;";
                    m.itf = false;
                } else if ("java/net/URL".equals(m.owner)
                        && "openConnection".equals(m.name)
                        && "(Ljava/net/Proxy;)Ljava/net/URLConnection;"
                                .equals(m.desc)) {
                    m.setOpcode(Opcodes.INVOKESTATIC);
                    m.owner = "com/marcomovie/host/OkHttpGuard";
                    m.desc = "(Ljava/net/URL;Ljava/net/Proxy;)"
                            + "Ljava/net/URLConnection;";
                    m.itf = false;
                }
            }
        }
    }

    // ---- dex2jar 丢构造器修复 ----
    //
    // 王二小真 jar 实测：167 个类转换后无 <init>，调用点被 dex2jar
    // 改成 `new Object(); Object.<init>()` 或 `new X(); Super.<init>()`，
    // JVM 验证器直接 VerifyError（ART 宽容、JVM 严格）。修复：
    //   a) new Object 按后续强类型使用推断真实类并改写；
    //   b) new X + Super.<init> 改 owner 为 X；
    //   c) 所有被调用但缺失的构造器合成（委托父类构造器）；
    //   d) 推断目标为抽象类/接口时合成具体子类（抽象方法默认返回）。

    private static void needCtor(Map<String, Set<String>> needed,
                                 String owner, String desc) {
        Set<String> set = needed.get(owner);
        if (set == null) {
            set = new HashSet<String>();
            needed.put(owner, set);
        }
        set.add(desc);
    }

    /** 收集调用点引用但目标类缺失的构造器。 */
    private static void collectMissingCtors(
            ClassNode node, Hierarchy hierarchy,
            Map<String, Set<String>> neededCtors) {
        for (MethodNode method : node.methods) {
            if (method.instructions == null) continue;
            for (AbstractInsnNode insn : method.instructions.toArray()) {
                if (!(insn instanceof MethodInsnNode)) continue;
                MethodInsnNode m = (MethodInsnNode) insn;
                if (m.getOpcode() == Opcodes.INVOKESPECIAL
                        && "<init>".equals(m.name)
                        && hierarchy.isPluginClass(m.owner)
                        && !hierarchy.existingCtors.contains(
                                m.owner + " " + m.desc)) {
                    needCtor(neededCtors, m.owner, m.desc);
                }
            }
        }
    }

    /**
     * new X 后调 Super.<init>（含存局部变量隔几条再调的形态）：
     * 改 owner 为 X 并合成 X 构造器。JVM 验证器要求 <init> 接收者
     * 未初始化类型与 owner 精确匹配，dex2jar 降级写法必 VerifyError。
     */
    private static void rewriteWrongInit(
            ClassNode node, Hierarchy hierarchy,
            Map<String, Set<String>> neededCtors) {
        for (MethodNode method : node.methods) {
            if (method.instructions == null) continue;
            AbstractInsnNode[] insns = method.instructions.toArray();
            for (int i = 0; i < insns.length; i++) {
                if (!(insns[i] instanceof TypeInsnNode)) continue;
                TypeInsnNode typeInsn = (TypeInsnNode) insns[i];
                if (typeInsn.getOpcode() != Opcodes.NEW
                        || "java/lang/Object".equals(typeInsn.desc)
                        || !hierarchy.isPluginClass(typeInsn.desc)) {
                    continue;
                }
                int localSlot = -1;
                if (i + 1 < insns.length
                        && insns[i + 1] instanceof
                                org.objectweb.asm.tree.VarInsnNode
                        && insns[i + 1].getOpcode() == Opcodes.ASTORE) {
                    localSlot = ((org.objectweb.asm.tree.VarInsnNode)
                            insns[i + 1]).var;
                }
                for (int j = i + 1; j < insns.length; j++) {
                    if (localSlot >= 0
                            && insns[j] instanceof
                                    org.objectweb.asm.tree.VarInsnNode
                            && insns[j].getOpcode() == Opcodes.ASTORE
                            && ((org.objectweb.asm.tree.VarInsnNode)
                                    insns[j]).var == localSlot
                            && j > i + 1) {
                        break; // 变量被覆盖，初始化窗口结束
                    }
                    if (!(insns[j] instanceof MethodInsnNode)) continue;
                    MethodInsnNode m = (MethodInsnNode) insns[j];
                    if (m.getOpcode() != Opcodes.INVOKESPECIAL
                            || !"<init>".equals(m.name)) {
                        if (localSlot < 0) break;
                        continue;
                    }
                    if (localSlot >= 0) {
                        // 接收者必须是 ALOAD 该局部（中间可能夹参数指令），
                        // 否则是别的对象的初始化，继续找。
                        boolean receiverMatches = false;
                        for (int k = Math.max(i + 1, j - 4); k < j; k++) {
                            if (insns[k] instanceof
                                        org.objectweb.asm.tree.VarInsnNode
                                    && insns[k].getOpcode() == Opcodes.ALOAD
                                    && ((org.objectweb.asm.tree.VarInsnNode)
                                            insns[k]).var == localSlot) {
                                receiverMatches = true;
                            }
                        }
                        if (!receiverMatches) continue;
                    }
                    if (!m.owner.equals(typeInsn.desc)
                            && hierarchy.isAssignable(
                                    m.owner, typeInsn.desc)) {
                        m.owner = typeInsn.desc;
                        needCtor(neededCtors, typeInsn.desc, m.desc);
                    }
                    break;
                }
            }
        }
    }


    /**
     * 构造器内直调祖先 <init>（dex2jar 跳过中间父类，如
     * Pan123.<init> 调 Object.<init> 而非 BaseMineProvider）：
     * JVM 要求 owner 为直接父类，改写并合成父类构造器。
     * 必须只改写针对 uninitializedThis 的首个 super/this 构造调用，
     * 绝不触碰构造器内部 `new Object()` 等字段初始化语句。
     */
    private static void rewriteSuperInit(
            ClassNode node, Hierarchy hierarchy,
            Map<String, Set<String>> neededCtors) {
        if (node.superName == null) return;
        for (MethodNode method : node.methods) {
            if (!"<init>".equals(method.name)
                    || method.instructions == null) continue;
            int pendingNews = 0;
            for (AbstractInsnNode insn : method.instructions.toArray()) {
                if (insn.getOpcode() == Opcodes.NEW) {
                    pendingNews++;
                    continue;
                }
                if (!(insn instanceof MethodInsnNode)) continue;
                MethodInsnNode m = (MethodInsnNode) insn;
                if (m.getOpcode() != Opcodes.INVOKESPECIAL
                        || !"<init>".equals(m.name)) {
                    continue;
                }
                if (pendingNews > 0) {
                    pendingNews--;
                    continue;
                }
                // 首个未配对 NEW 的 <init> 即当前对象的 super/this 构造调用。
                if (!m.owner.equals(node.superName)
                        && !m.owner.equals(node.name)
                        && hierarchy.isAssignable(m.owner, node.name)) {
                    m.owner = node.superName;
                    if (hierarchy.isPluginClass(node.superName)) {
                        needCtor(neededCtors, node.superName, m.desc);
                    }
                }
                break;
            }
        }
    }

    /**
     * dex2jar 默认写出 Java 6 (V1_6=50) 类文件；若接口含 Java 8 default/static/bridge
     * 方法（如 protobuf MessageOrBuilder 的 0x1041 bridge 方法），OpenJDK 验证器直接抛
     * ClassFormatError("has illegal modifiers")。按 JVMS §4.6 将此类接口提升至 V1_8/V1_9。
     */
    private static void fixInterfaceCompatibility(ClassNode node) {
        if ((node.access & Opcodes.ACC_INTERFACE) == 0) return;
        int major = node.version & 0xFFFF;
        int minVersion = major;
        for (MethodNode m : node.methods) {
            if ("<clinit>".equals(m.name)) continue;
            boolean hasCode = m.instructions != null && m.instructions.size() > 0;
            m.access &= ~(Opcodes.ACC_FINAL | Opcodes.ACC_SYNCHRONIZED | Opcodes.ACC_NATIVE);
            if (!hasCode) {
                m.access |= Opcodes.ACC_ABSTRACT | Opcodes.ACC_PUBLIC;
                m.access &= ~(Opcodes.ACC_PRIVATE | Opcodes.ACC_PROTECTED | Opcodes.ACC_STATIC);
            } else {
                m.access &= ~Opcodes.ACC_ABSTRACT;
                if ((m.access & Opcodes.ACC_PRIVATE) != 0) {
                    if (minVersion < Opcodes.V9) minVersion = Opcodes.V9;
                } else {
                    m.access = (m.access & ~Opcodes.ACC_PROTECTED) | Opcodes.ACC_PUBLIC;
                    if (minVersion < Opcodes.V1_8) minVersion = Opcodes.V1_8;
                }
            }
        }
        if (minVersion > major) {
            node.version = minVersion;
        }
    }

    /**
     * 已知 Android native 壳/加密库纯 Java 改写（iOS 无 ELF .so 加载能力）：
     *   - com/github/catvod/utils/FishNative  → FishNativeShim（摸鱼儿 FishGuard-v8.so）
     *   - com/wexfnw/libso/LoadNiMa           → WexNativeShim（王二小 libwex_v8.so）
     *   - com/github/catvod/spider/MyCrypto   → WexNativeShim（王二小 libdecjni.so）
     *   - com/github/catvod/spider/GoProxy    → 空实现（王二小 libwexproxy.so 本地代理守护）
     * 直接改写目标类方法体并剥离 ACC_NATIVE，同时拦截直调与反射调用。
     */
    private static void rewriteKnownNativeClasses(ClassNode node) {
        String name = node.name;
        if ("com/github/catvod/utils/FishNative".equals(name)) {
            for (MethodNode m : node.methods) {
                if ("load".equals(m.name) || "loadAndRegister".equals(m.name)) {
                    replaceWithDefaultReturn(m);
                } else if ((m.access & Opcodes.ACC_NATIVE) != 0) {
                    if (hostHasStaticMethod(FishNativeShim.class, m.name, m.desc)) {
                        replaceWithStaticForward(m, "com/marcomovie/host/FishNativeShim", m.name);
                    } else {
                        replaceWithDefaultReturn(m);
                    }
                }
            }
        } else if ("com/wexfnw/libso/LoadNiMa".equals(name)) {
            for (MethodNode m : node.methods) {
                if ("<clinit>".equals(m.name) || ("init".equals(m.name) && "()V".equals(m.desc))) {
                    replaceWithDefaultReturn(m);
                } else if ((m.access & Opcodes.ACC_NATIVE) != 0) {
                    String target = mapLoadNiMaMethod(m.name);
                    if (target != null && hostHasStaticMethod(WexNativeShim.class, target, m.desc)) {
                        replaceWithStaticForward(m, "com/marcomovie/host/WexNativeShim", target);
                    } else {
                        replaceWithDefaultReturn(m);
                    }
                }
            }
        } else if ("com/github/catvod/spider/MyCrypto".equals(name)) {
            for (MethodNode m : node.methods) {
                if ("<clinit>".equals(m.name)) {
                    replaceWithDefaultReturn(m);
                } else if ((m.access & Opcodes.ACC_NATIVE) != 0) {
                    String target = mapMyCryptoMethod(m.name);
                    if (target != null && hostHasStaticMethod(WexNativeShim.class, target, m.desc)) {
                        replaceWithStaticForward(m, "com/marcomovie/host/WexNativeShim", target);
                    } else {
                        replaceWithDefaultReturn(m);
                    }
                }
            }
        } else if ("com/github/catvod/spider/GoProxy".equals(name)) {
            for (MethodNode m : node.methods) {
                if ("load".equals(m.name) || (m.access & Opcodes.ACC_NATIVE) != 0) {
                    replaceWithDefaultReturn(m);
                }
            }
        }
    }

    private static String mapLoadNiMaMethod(String name) {
        if ("init".equals(name)) return "loadNiMaInit";
        if ("contains".equals(name)) return "loadNiMaContains";
        if ("decode".equals(name)) return "loadNiMaDecode";
        if ("decodedata".equals(name)) return "loadNiMaDecodeData";
        if ("encode".equals(name)) return "loadNiMaEncode";
        if ("helloJNI".equals(name)) return "loadNiMaHelloJNI";
        return null;
    }

    private static String mapMyCryptoMethod(String name) {
        if ("Awdm".equals(name)) return "myCryptoAwdm";
        if ("extDe".equals(name)) return "myCryptoExtDe";
        if ("md5".equals(name)) return "myCryptoMd5";
        if ("sha1".equals(name)) return "myCryptoSha1";
        if ("sha256".equals(name)) return "myCryptoSha256";
        if ("aesCbcEncrypt".equals(name)) return "myCryptoAesCbcEncrypt";
        if ("aesCbcDecrypt".equals(name)) return "myCryptoAesCbcDecrypt";
        if ("aesEcbEncrypt".equals(name)) return "myCryptoAesEcbEncrypt";
        if ("aesEcbDecrypt".equals(name)) return "myCryptoAesEcbDecrypt";
        if ("rungo".equals(name)) return "myCryptoRungo";
        return null;
    }

    private static boolean hostHasStaticMethod(Class<?> clazz, String name, String desc) {
        for (java.lang.reflect.Method m : clazz.getDeclaredMethods()) {
            if (!m.getName().equals(name)) continue;
            if (!java.lang.reflect.Modifier.isStatic(m.getModifiers())) continue;
            if (org.objectweb.asm.Type.getMethodDescriptor(m).equals(desc)) return true;
        }
        return false;
    }

    private static void replaceWithStaticForward(MethodNode method,
                                                 String targetOwner,
                                                 String targetName) {
        method.access &= ~Opcodes.ACC_NATIVE;
        InsnList insns = new InsnList();
        int slot = (method.access & Opcodes.ACC_STATIC) != 0 ? 0 : 1;
        for (org.objectweb.asm.Type arg : org.objectweb.asm.Type.getArgumentTypes(method.desc)) {
            insns.add(new org.objectweb.asm.tree.VarInsnNode(arg.getOpcode(Opcodes.ILOAD), slot));
            slot += arg.getSize();
        }
        insns.add(new MethodInsnNode(Opcodes.INVOKESTATIC, targetOwner, targetName, method.desc, false));
        org.objectweb.asm.Type ret = org.objectweb.asm.Type.getReturnType(method.desc);
        insns.add(new InsnNode(ret.getOpcode(Opcodes.IRETURN)));
        method.instructions = insns;
        method.tryCatchBlocks = new ArrayList<TryCatchBlockNode>();
        method.localVariables = null;
        method.maxStack = Math.max(4, slot + 2);
        method.maxLocals = Math.max(4, slot + 2);
    }

    private static void replaceWithDefaultReturn(MethodNode method) {
        method.access &= ~Opcodes.ACC_NATIVE;
        InsnList insns = new InsnList();
        org.objectweb.asm.Type ret = org.objectweb.asm.Type.getReturnType(method.desc);
        switch (ret.getSort()) {
            case org.objectweb.asm.Type.VOID:
                insns.add(new InsnNode(Opcodes.RETURN));
                break;
            case org.objectweb.asm.Type.BOOLEAN:
            case org.objectweb.asm.Type.BYTE:
            case org.objectweb.asm.Type.CHAR:
            case org.objectweb.asm.Type.SHORT:
            case org.objectweb.asm.Type.INT:
                insns.add(new InsnNode(Opcodes.ICONST_0));
                insns.add(new InsnNode(Opcodes.IRETURN));
                break;
            case org.objectweb.asm.Type.LONG:
                insns.add(new InsnNode(Opcodes.LCONST_0));
                insns.add(new InsnNode(Opcodes.LRETURN));
                break;
            case org.objectweb.asm.Type.FLOAT:
                insns.add(new InsnNode(Opcodes.FCONST_0));
                insns.add(new InsnNode(Opcodes.FRETURN));
                break;
            case org.objectweb.asm.Type.DOUBLE:
                insns.add(new InsnNode(Opcodes.DCONST_0));
                insns.add(new InsnNode(Opcodes.DRETURN));
                break;
            default:
                insns.add(new InsnNode(Opcodes.ACONST_NULL));
                insns.add(new InsnNode(Opcodes.ARETURN));
                break;
        }
        method.instructions = insns;
        method.tryCatchBlocks = new ArrayList<TryCatchBlockNode>();
        method.localVariables = null;
        method.maxStack = 2;
        method.maxLocals = 8;
    }

    /**
     * 降级 NEW 强类型使用推断：dex2jar 在目标类构造器缺失时把
     * NEW 目标降为 Object 或其超类（如 new c1/o → new h1/a）。
     * 按同方法后续使用推断真实类（必须是 NEW 类型的严格子类）：
     * 存局部变量时 putfield/getfield owner > checkcast >
     * invokevirtual owner；立即消费时方法参数类型 > 字段类型 >
     * checkcast（接收者 owner 是调用方自身，不能作候选）。
     * 无强类型使用（真·锁对象等）不改。
     */
    private static void rewriteNewObject(
            ClassNode node, Hierarchy hierarchy,
            Map<String, byte[]> synthesized,
            Map<String, Set<String>> neededCtors) {
        for (MethodNode method : node.methods) {
            if (method.instructions == null) continue;
            AbstractInsnNode[] insns = method.instructions.toArray();
            for (int i = 0; i < insns.length; i++) {
                if (!(insns[i] instanceof TypeInsnNode)) continue;
                TypeInsnNode typeInsn = (TypeInsnNode) insns[i];
                if (typeInsn.getOpcode() != Opcodes.NEW) continue;
                String newType = typeInsn.desc;
                // 找配对 <init>：DUP 紧跟，或 ASTORE 后 ALOAD 再调。
                MethodInsnNode initCall = null;
                int localSlot = -1;
                if (i + 1 < insns.length
                        && insns[i + 1] instanceof
                                org.objectweb.asm.tree.VarInsnNode
                        && insns[i + 1].getOpcode() == Opcodes.ASTORE) {
                    localSlot = ((org.objectweb.asm.tree.VarInsnNode)
                            insns[i + 1]).var;
                }
                // DUP 形态：NEW DUP <init> ASTORE，init 后才是存局部。
                if (localSlot < 0) {
                    for (int j = i + 1; j < Math.min(insns.length, i + 8); j++) {
                        if (insns[j] instanceof MethodInsnNode
                                && insns[j].getOpcode()
                                        == Opcodes.INVOKESPECIAL
                                && "<init>".equals(
                                        ((MethodInsnNode) insns[j]).name)) {
                            if (j + 1 < insns.length
                                    && insns[j + 1] instanceof
                                            org.objectweb.asm.tree.VarInsnNode
                                    && insns[j + 1].getOpcode()
                                            == Opcodes.ASTORE) {
                                localSlot = ((org.objectweb.asm.tree
                                        .VarInsnNode) insns[j + 1]).var;
                            }
                            break;
                        }
                    }
                }
                for (int j = i + 1; j < insns.length; j++) {
                    if (localSlot >= 0
                            && insns[j] instanceof
                                    org.objectweb.asm.tree.VarInsnNode
                            && insns[j].getOpcode() == Opcodes.ASTORE
                            && ((org.objectweb.asm.tree.VarInsnNode)
                                    insns[j]).var == localSlot
                            && j > i + 1) {
                        break;
                    }
                    if (!(insns[j] instanceof MethodInsnNode)) continue;
                    MethodInsnNode m = (MethodInsnNode) insns[j];
                    if (m.getOpcode() == Opcodes.INVOKESPECIAL
                            && "<init>".equals(m.name)
                            && (m.owner.equals(newType)
                                    || hierarchy.isAssignable(
                                            m.owner, newType))) {
                        initCall = m;
                    }
                    break;
                }
                if (initCall == null) continue;
                String candidate = inferNewObjectTarget(
                        insns, i, localSlot, newType, hierarchy);
                if (candidate == null || candidate.equals(newType)) {
                    continue;
                }
                String target = concreteTarget(
                        candidate, initCall.desc, hierarchy, synthesized, neededCtors);
                if (target == null || target.equals(newType)) continue;
                typeInsn.desc = target;
                // 合成实现类构造器为 ()V；若目标类已有同签名构造器（如
                // BitArray.clone 跳过非平凡 <init>()V），附加 Void 哨兵参数
                // 走独立纯转发构造器，避免误触发原构造器副作用。
                if (target.endsWith("$mmImpl")) {
                    initCall.desc = "()V";
                } else if (hierarchy.existingCtors.contains(
                        target + " " + initCall.desc)
                        && !target.equals(initCall.owner)) {
                    int rp = initCall.desc.lastIndexOf(')');
                    if (rp >= 0) {
                        method.instructions.insertBefore(initCall,
                                new InsnNode(Opcodes.ACONST_NULL));
                        initCall.desc = initCall.desc.substring(0, rp)
                                + "Ljava/lang/Void;)"
                                + initCall.desc.substring(rp + 1);
                    }
                }
                initCall.owner = target;
                needCtor(neededCtors, target, initCall.desc);
            }
        }
    }

    private static String inferNewObjectTarget(
            AbstractInsnNode[] insns, int from, int localSlot,
            String newType, Hierarchy hierarchy) {
        String fieldOwner = null;
        String checkcast = null;
        String invokeOwner = null;
        String argType = null;
        String fieldType = null;
        int limit = localSlot >= 0 ? insns.length
                : Math.min(insns.length, from + 8);
        boolean seenInit = false;
        for (int j = from + 1; j < limit; j++) {
            AbstractInsnNode insn = insns[j];
            if (localSlot < 0 && !seenInit) {
                if (insn instanceof MethodInsnNode
                        && insn.getOpcode() == Opcodes.INVOKESPECIAL
                        && "<init>".equals(((MethodInsnNode) insn).name)) {
                    seenInit = true;
                }
                continue;
            }
            boolean receiverMatches = localSlot >= 0
                    && receiverIsLocal(insns, j, localSlot);
            if (insn instanceof FieldInsnNode) {
                FieldInsnNode f = (FieldInsnNode) insns[j];
                if (fieldOwner == null
                        && (localSlot < 0 || receiverMatches)
                        && hierarchy.isPluginClass(f.owner)
                        && isStrictSubclass(f.owner, newType, hierarchy)) {
                    fieldOwner = f.owner;
                }
                if (fieldType == null
                        && (localSlot < 0 || valueIsLocal(insns, j, localSlot))
                        && f.desc.startsWith("L")
                        && f.desc.endsWith(";")) {
                    String t = f.desc.substring(1, f.desc.length() - 1);
                    if (isStrictSubclass(t, newType, hierarchy)) {
                        fieldType = t;
                    }
                }
                // 栈顶新建对象被 PUTSTATIC/PUTFIELD 直接消费后，后续指令属其他语句，立即止扫。
                if (localSlot < 0
                        && (f.getOpcode() == Opcodes.PUTSTATIC
                                || f.getOpcode() == Opcodes.PUTFIELD)) {
                    break;
                }
            } else if (insn instanceof TypeInsnNode
                    && insn.getOpcode() == Opcodes.CHECKCAST) {
                String t = ((TypeInsnNode) insn).desc;
                if (checkcast == null && !t.startsWith("[")
                        && (localSlot < 0 || receiverMatches)
                        && isStrictSubclass(t, newType, hierarchy)) {
                    checkcast = t;
                }
            } else if (insn instanceof MethodInsnNode) {
                MethodInsnNode m = (MethodInsnNode) insn;
                if (invokeOwner == null
                        && (localSlot < 0 || receiverMatches)
                        && (m.getOpcode() == Opcodes.INVOKEVIRTUAL
                                || m.getOpcode() == Opcodes.INVOKEINTERFACE)
                        && isStrictSubclass(m.owner, newType, hierarchy)) {
                    invokeOwner = m.owner;
                }
                if (argType == null
                        && (localSlot < 0 || valueIsLocal(insns, j, localSlot))
                        && m.getOpcode() != Opcodes.INVOKESPECIAL) {
                    for (org.objectweb.asm.Type arg
                            : org.objectweb.asm.Type
                                    .getArgumentTypes(m.desc)) {
                        if (arg.getSort()
                                == org.objectweb.asm.Type.OBJECT
                                && isStrictSubclass(arg.getInternalName(),
                                        newType, hierarchy)) {
                            argType = arg.getInternalName();
                            break;
                        }
                    }
                }
                if (localSlot < 0) break;
            } else if (localSlot < 0) {
                int op = insn.getOpcode();
                if (op == Opcodes.NEW || op == Opcodes.ARETURN
                        || op == Opcodes.ATHROW || op == Opcodes.POP
                        || op == Opcodes.AASTORE) {
                    break;
                }
            }
            if (localSlot >= 0
                    && insn instanceof org.objectweb.asm.tree.VarInsnNode
                    && insn.getOpcode() == Opcodes.ASTORE
                    && ((org.objectweb.asm.tree.VarInsnNode) insn).var
                            == localSlot
                    && j > from + 4) {
                break;
            }
        }
        if (localSlot >= 0) {
            // 字段类型是接口/抽象类且 owner 不实现它时，对象更可能
            // 是字段值本身（如 try/catch 兜底 new Object 存入接口
            // 字段）；字段类型是 String 等具体值类型时对象是接收者。
            if (fieldType != null && fieldOwner != null
                    && !hierarchy.isAssignable(fieldType, fieldOwner)) {
                if (hierarchy.isPluginClass(fieldType)
                        && (hierarchy.classAccess(fieldType)
                                & (Opcodes.ACC_INTERFACE
                                        | Opcodes.ACC_ABSTRACT)) != 0) {
                    return fieldType;
                }
            }
            if (fieldOwner != null) return fieldOwner;
            if (checkcast != null) return checkcast;
            if (invokeOwner != null) return invokeOwner;
            if (argType != null) return argType;
            return fieldType;
        }
        if (argType != null) return argType;
        if (fieldType != null) return fieldType;
        return checkcast;
    }

    /** 紧前窗口内是否有 ALOAD 指定局部（用于判断该局部是否作为字段值或方法参数传入）。 */
    private static boolean valueIsLocal(AbstractInsnNode[] insns,
                                        int index, int localSlot) {
        for (int k = Math.max(0, index - 6); k < index; k++) {
            if (insns[k] instanceof org.objectweb.asm.tree.VarInsnNode
                    && insns[k].getOpcode() == Opcodes.ALOAD
                    && ((org.objectweb.asm.tree.VarInsnNode) insns[k]).var
                            == localSlot) {
                return true;
            }
        }
        return false;
    }


    /** 指令接收者是否为 ALOAD 指定局部（向前窗口内最早的 ALOAD）。 */
    private static boolean receiverIsLocal(AbstractInsnNode[] insns,
                                           int index, int localSlot) {
        for (int k = Math.max(0, index - 6); k < index; k++) {
            if (insns[k] instanceof org.objectweb.asm.tree.VarInsnNode
                    && insns[k].getOpcode() == Opcodes.ALOAD) {
                return ((org.objectweb.asm.tree.VarInsnNode) insns[k]).var
                        == localSlot;
            }
        }
        return false;
    }

    /**
     * dex2jar 把 NEW 目标降成无关插件类时（如 new y3/i0 实为
     * x3/o 子类），接收者强类型使用可作候选：候选与 NEW 类型
     * 互不为父子、且都在 jar 内（host 类 legit 用法不误伤）。
     */


    private static boolean isStrictSubclass(String candidate, String base,
                                            Hierarchy hierarchy) {
        return candidate != null && !candidate.equals(base)
                && hierarchy.isAssignable(base, candidate);
    }

    /**
     * 推断目标转可实例化类：具体类原样；抽象类/接口合成具体子类
     * （抽象方法默认返回），保证验证器与运行期都不抛。
     */
    private static String concreteTarget(
            String candidate, String initDesc, Hierarchy hierarchy,
            Map<String, byte[]> synthesized,
            Map<String, Set<String>> neededCtors) {
        if (!hierarchy.isPluginClass(candidate)) {
            // host 类（如 java/util/ArrayList 被降级时）：仅在确为可实例化具体类
            // 且具备对应构造器时才改写，杜绝把 new Object() 错改成 new java/util/Map()。
            try {
                Class<?> clazz = Class.forName(
                        candidate.replace('/', '.'), false,
                        DexConvert.class.getClassLoader());
                int mod = clazz.getModifiers();
                if (clazz.isInterface() || java.lang.reflect.Modifier.isAbstract(mod)
                        || !hostHasCtor(candidate, initDesc)) {
                    return null;
                }
                return candidate;
            } catch (Throwable t) {
                return null;
            }
        }
        int access = hierarchy.classAccess(candidate);
        boolean isInterface = (access & Opcodes.ACC_INTERFACE) != 0;
        boolean isAbstract = (access & Opcodes.ACC_ABSTRACT) != 0;
        if (!isInterface && !isAbstract) return candidate;
        String implName = candidate + "$mmImpl";
        if (!synthesized.containsKey(implName)) {
            synthesized.put(implName, synthesizeImpl(
                    implName, candidate, isInterface, hierarchy));
            // 合成类构造器已自带，父类构造器缺失时补合成。
            if (!isInterface) {
                String sup = hierarchy.superOf.get(candidate);
                if (sup != null && hierarchy.isPluginClass(sup)) {
                    needCtor(neededCtors, sup, "()V");
                }
                needCtor(neededCtors, candidate, "()V");
            }
        }
        return implName;
    }

    private static byte[] synthesizeImpl(String implName, String candidate,
                                         boolean isInterface,
                                         Hierarchy hierarchy) {
        ClassWriter cw = new ClassWriter(ClassWriter.COMPUTE_FRAMES) {
            @Override protected String getCommonSuperClass(String a,
                                                           String b) {
                return hierarchy.commonSuperClass(a, b);
            }
        };
        cw.visit(Opcodes.V1_8, Opcodes.ACC_PUBLIC | Opcodes.ACC_SUPER,
                implName, null,
                isInterface ? "java/lang/Object" : candidate,
                isInterface ? new String[] {candidate} : null);
        MethodVisitor ctor = cw.visitMethod(Opcodes.ACC_PUBLIC, "<init>",
                "()V", null, null);
        ctor.visitCode();
        ctor.visitVarInsn(Opcodes.ALOAD, 0);
        ctor.visitMethodInsn(Opcodes.INVOKESPECIAL,
                isInterface ? "java/lang/Object" : candidate,
                "<init>", "()V", false);
        ctor.visitInsn(Opcodes.RETURN);
        ctor.visitMaxs(1, 1);
        ctor.visitEnd();
        // 收集候选类及祖先全部抽象方法（去重），默认返回实现。
        Map<String, MethodSig> abstractMethods =
                new LinkedHashMap<String, MethodSig>();
        collectAbstractMethods(candidate, hierarchy, abstractMethods,
                new HashSet<String>());
        for (MethodSig m : abstractMethods.values()) {
            if (m == null || "<init>".equals(m.name)
                    || "<clinit>".equals(m.name)) {
                continue;
            }
            MethodVisitor mv = cw.visitMethod(Opcodes.ACC_PUBLIC,
                    m.name, m.desc, null, null);
            mv.visitCode();
            org.objectweb.asm.Type ret =
                    org.objectweb.asm.Type.getReturnType(m.desc);
            switch (ret.getSort()) {
                case org.objectweb.asm.Type.VOID:
                    mv.visitInsn(Opcodes.RETURN);
                    break;
                case org.objectweb.asm.Type.BOOLEAN:
                case org.objectweb.asm.Type.BYTE:
                case org.objectweb.asm.Type.CHAR:
                case org.objectweb.asm.Type.SHORT:
                case org.objectweb.asm.Type.INT:
                    mv.visitInsn(Opcodes.ICONST_0);
                    mv.visitInsn(Opcodes.IRETURN);
                    break;
                case org.objectweb.asm.Type.LONG:
                    mv.visitInsn(Opcodes.LCONST_0);
                    mv.visitInsn(Opcodes.LRETURN);
                    break;
                case org.objectweb.asm.Type.FLOAT:
                    mv.visitInsn(Opcodes.FCONST_0);
                    mv.visitInsn(Opcodes.FRETURN);
                    break;
                case org.objectweb.asm.Type.DOUBLE:
                    mv.visitInsn(Opcodes.DCONST_0);
                    mv.visitInsn(Opcodes.DRETURN);
                    break;
                default:
                    mv.visitInsn(Opcodes.ACONST_NULL);
                    mv.visitInsn(Opcodes.ARETURN);
                    break;
            }
            mv.visitMaxs(2, 8);
            mv.visitEnd();
        }
        cw.visitEnd();
        return cw.toByteArray();
    }

    private static void collectAbstractMethods(
            String name, Hierarchy hierarchy,
            Map<String, MethodSig> out, Set<String> seen) {
        if (name == null || !seen.add(name)) return;
        ClassNode node = hierarchy.nodesByName.get(name);
        if (node != null) {
            for (MethodNode m : node.methods) {
                if ((m.access & Opcodes.ACC_ABSTRACT) != 0) {
                    if (!out.containsKey(m.name + m.desc)) {
                        out.put(m.name + m.desc, new MethodSig(m.access, m.name, m.desc));
                    }
                } else if (!"<init>".equals(m.name)
                        && !"<clinit>".equals(m.name)) {
                    out.remove(m.name + m.desc);
                    out.put(m.name + m.desc, null);
                }
            }
        } else {
            List<MethodSig> sigs = hierarchy.headerMethods.get(name);
            if (sigs != null) {
                for (MethodSig m : sigs) {
                    if ((m.access & Opcodes.ACC_ABSTRACT) != 0) {
                        if (!out.containsKey(m.name + m.desc)) {
                            out.put(m.name + m.desc, m);
                        }
                    } else if (!"<init>".equals(m.name)
                            && !"<clinit>".equals(m.name)) {
                        out.remove(m.name + m.desc);
                        out.put(m.name + m.desc, null);
                    }
                }
            }
        }
        collectAbstractMethods(hierarchy.superOf.get(name), hierarchy,
                out, seen);
        List<String> ifaces = hierarchy.interfacesOf.get(name);
        if (ifaces != null) {
            for (String iface : ifaces) {
                collectAbstractMethods(iface, hierarchy, out, seen);
            }
        }
    }

    /** 为单个按需加载类合成所有已登记的缺失构造器（并沿父类链继续登记缺失的父类构造器）。 */
    static void synthesizeConstructorsForNode(
            ClassNode node, Hierarchy hierarchy,
            Map<String, Set<String>> neededCtors) {
        if ((node.access & Opcodes.ACC_INTERFACE) != 0) return;
        Set<String> reqs = neededCtors.get(node.name);
        if (reqs == null || reqs.isEmpty()) return;
        List<String> descs;
        synchronized (reqs) {
            descs = new ArrayList<String>(reqs);
        }
        Set<String> present = new HashSet<String>();
        for (MethodNode m : node.methods) {
            if ("<init>".equals(m.name)) present.add(m.desc);
        }
        String sup = node.superName == null ? "java/lang/Object" : node.superName;
        for (String desc : descs) {
            if (present.contains(desc)) continue;
            present.add(desc);
            boolean superInJar = hierarchy.isPluginClass(sup);
            boolean superHasSame = hierarchy.existingCtors.contains(sup + " " + desc)
                    || (neededCtors.containsKey(sup) && neededCtors.get(sup).contains(desc));
            if (superInJar && !superHasSame && !hierarchy.existingCtors.contains(sup + " ()V")) {
                needCtor(neededCtors, sup, "()V");
            }
            MethodNode ctor = buildForwardingCtor(sup, desc, superHasSame, superInJar);
            node.methods.add(ctor);
            hierarchy.existingCtors.add(node.name + " " + desc);
        }
    }

    private static MethodNode buildForwardingCtor(String sup, String desc,
                                                  boolean superHasSame, boolean superInJar) {
        MethodNode ctor = new MethodNode(Opcodes.ACC_PUBLIC, "<init>", desc, null, null);
        InsnList insns = new InsnList();
        insns.add(new org.objectweb.asm.tree.VarInsnNode(Opcodes.ALOAD, 0));
        if (superHasSame) {
            int slot = 1;
            for (org.objectweb.asm.Type arg : org.objectweb.asm.Type.getArgumentTypes(desc)) {
                insns.add(new org.objectweb.asm.tree.VarInsnNode(arg.getOpcode(Opcodes.ILOAD), slot));
                slot += arg.getSize();
            }
            insns.add(new MethodInsnNode(Opcodes.INVOKESPECIAL, sup, "<init>", desc, false));
        } else if (superInJar || hostHasCtor(sup, "()V")) {
            insns.add(new MethodInsnNode(Opcodes.INVOKESPECIAL, sup, "<init>", "()V", false));
        } else {
            String hostDesc = hostCtorDesc(sup);
            for (org.objectweb.asm.Type arg : org.objectweb.asm.Type.getArgumentTypes(hostDesc)) {
                insns.add(defaultValueInsn(arg));
            }
            insns.add(new MethodInsnNode(Opcodes.INVOKESPECIAL, sup, "<init>", hostDesc, false));
        }
        insns.add(new InsnNode(Opcodes.RETURN));
        ctor.instructions = insns;
        ctor.maxStack = 16;
        ctor.maxLocals = 16;
        return ctor;
    }

    /** 单类内递归环注入（自递归与同类互递归），O(methods) 无全包图构建开销。 */
    static void injectStackGuardsSingleClass(ClassNode node) {
        if (node == null || node.methods == null || node.methods.isEmpty()) return;
        Map<String, ClassNode> single = Collections.singletonMap(node.name + ".class", node);
        injectStackGuards(single);
    }

    /**
     * 合成缺失构造器：委托父类同签名构造器，父类也没有则递归合成
     * 父类并委托其无参构造器（参数丢弃，字段保持默认值）。
     */
    private static void synthesizeConstructors(
            Map<String, ClassNode> nodes, Hierarchy hierarchy,
            Map<String, Set<String>> neededCtors) {
        // 迭代到不动点：合成构造器可能暴露父类构造器缺失。
        boolean progressed = true;
        Set<String> done = new HashSet<String>();
        while (progressed) {
            progressed = false;
            for (Map.Entry<String, Set<String>> e
                    : new ArrayList<Map.Entry<String, Set<String>>>(
                            neededCtors.entrySet())) {
                ClassNode node = hierarchy.nodesByName.get(e.getKey());
                if (node == null) continue;
                for (String desc : e.getValue()) {
                    String key = e.getKey() + " " + desc;
                    if (done.contains(key)
                            || hierarchy.existingCtors.contains(key)) {
                        continue;
                    }
                    done.add(key);
                    progressed = true;
                    String sup = node.superName == null
                            ? "java/lang/Object" : node.superName;
                    boolean superHasSame = hierarchy.existingCtors
                            .contains(sup + " " + desc)
                            || (neededCtors.containsKey(sup)
                                    && neededCtors.get(sup).contains(desc));
                    boolean superInJar =
                            hierarchy.nodesByName.containsKey(sup);
                    if (superInJar && !superHasSame
                            && !hierarchy.existingCtors.contains(
                                    sup + " ()V")) {
                        needCtor(neededCtors, sup, "()V");
                    }
                    MethodNode ctor = new MethodNode(Opcodes.ACC_PUBLIC,
                            "<init>", desc, null, null);
                    org.objectweb.asm.tree.InsnList insns =
                            new org.objectweb.asm.tree.InsnList();
                    insns.add(new org.objectweb.asm.tree.VarInsnNode(
                            Opcodes.ALOAD, 0));
                    if (superHasSame) {
                        int slot = 1;
                        for (org.objectweb.asm.Type arg
                                : org.objectweb.asm.Type
                                        .getArgumentTypes(desc)) {
                            insns.add(new org.objectweb.asm.tree.VarInsnNode(
                                    arg.getOpcode(Opcodes.ILOAD), slot));
                            slot += arg.getSize();
                        }
                        insns.add(new MethodInsnNode(Opcodes.INVOKESPECIAL,
                                sup, "<init>", desc, false));
                    } else if (superInJar
                            || hostHasCtor(sup, "()V")) {
                        insns.add(new MethodInsnNode(Opcodes.INVOKESPECIAL,
                                sup, "<init>", "()V", false));
                    } else {
                        // host 父类无无参构造器（如 Enum 只有
                        // (String,int)）：选参数最少的真实构造器填默认值。
                        String hostDesc = hostCtorDesc(sup);
                        for (org.objectweb.asm.Type arg
                                : org.objectweb.asm.Type
                                        .getArgumentTypes(hostDesc)) {
                            insns.add(defaultValueInsn(arg));
                        }
                        insns.add(new MethodInsnNode(Opcodes.INVOKESPECIAL,
                                sup, "<init>", hostDesc, false));
                    }
                    insns.add(new org.objectweb.asm.tree.InsnNode(
                            Opcodes.RETURN));
                    ctor.instructions = insns;
                    ctor.maxStack = 16;
                    ctor.maxLocals = 16;
                    node.methods.add(ctor);
                    hierarchy.existingCtors.add(key);
                }
            }
        }
    }


    private static boolean hostHasCtor(String internalName, String desc) {
        return desc.equals(hostCtorDesc(internalName, desc));
    }

    /** host 类构造器描述符：优先 exact，其次参数最少者；找不到回 ()V。 */
    private static String hostCtorDesc(String internalName) {
        return hostCtorDesc(internalName, null);
    }

    private static String hostCtorDesc(String internalName, String exact) {
        try {
            Class<?> clazz = Class.forName(
                    internalName.replace('/', '.'), false,
                    DexConvert.class.getClassLoader());
            String best = null;
            int bestArgs = Integer.MAX_VALUE;
            for (java.lang.reflect.Constructor<?> ctor
                    : clazz.getDeclaredConstructors()) {
                StringBuilder sb = new StringBuilder("(");
                for (Class<?> param : ctor.getParameterTypes()) {
                    sb.append(org.objectweb.asm.Type
                            .getDescriptor(param));
                }
                sb.append(")V");
                String desc = sb.toString();
                if (desc.equals(exact)) return desc;
                if (ctor.getParameterCount() < bestArgs) {
                    bestArgs = ctor.getParameterCount();
                    best = desc;
                }
            }
            return best == null ? "()V" : best;
        } catch (Throwable t) {
            return "()V";
        }
    }

    private static AbstractInsnNode defaultValueInsn(
            org.objectweb.asm.Type type) {
        switch (type.getSort()) {
            case org.objectweb.asm.Type.BOOLEAN:
            case org.objectweb.asm.Type.BYTE:
            case org.objectweb.asm.Type.CHAR:
            case org.objectweb.asm.Type.SHORT:
            case org.objectweb.asm.Type.INT:
                return new org.objectweb.asm.tree.InsnNode(Opcodes.ICONST_0);
            case org.objectweb.asm.Type.LONG:
                return new org.objectweb.asm.tree.InsnNode(Opcodes.LCONST_0);
            case org.objectweb.asm.Type.FLOAT:
                return new org.objectweb.asm.tree.InsnNode(Opcodes.FCONST_0);
            case org.objectweb.asm.Type.DOUBLE:
                return new org.objectweb.asm.tree.InsnNode(Opcodes.DCONST_0);
            default:
                // String 填空串（Enum name 等不接受 null 的场景）。
                if ("java/lang/String".equals(type.getInternalName())) {
                    return new org.objectweb.asm.tree.LdcInsnNode("");
                }
                return new org.objectweb.asm.tree.InsnNode(Opcodes.ACONST_NULL);
        }
    }

    /** Android/BC 算法命名 → SunJCE 命名（仅 transformation 形态）。 */
    static String rewriteAlgorithmName(String value) {
        if (value.contains("PKCS7Padding")) {
            value = value.replace("PKCS7Padding", "PKCS5Padding");
        }
        if (value.contains("/None/")) {
            value = value.replace("/None/", "/ECB/");
        }
        return value;
    }

    // ---- 递归栈深守卫注入 ----
    //
    // AiNew/花卷崩溃形态：混淆类 merge.y3.m.c 虚调用深递归，
    // 原生栈打穿后 Zero 信号处理 ShouldNotCall SIGABRT，进程内
    // 不可捕获。大栈执行器（64MB）解决正常深度；本守卫兜底
    // 病态/无限递归：调用图强连通分量（SCC）内的方法在入口
    // StackGuard.enter() 计数、所有出口 exit()，超限抛可捕获
    // StackOverflowError，该站报错跳过、App 存活。
    // 只注入环内方法，非递归代码零开销；构造器/<clinit> 不注入
    // （super 调用前不能插指令，且构造递归必经普通方法中转）。

    private static int injectStackGuards(Map<String, ClassNode> nodes) {
        Map<String, MethodNode> methods =
                new LinkedHashMap<String, MethodNode>();
        for (ClassNode node : nodes.values()) {
            if (node == null) continue;
            for (MethodNode method : node.methods) {
                if (method.instructions == null
                        || method.instructions.size() == 0
                        || (method.access & (Opcodes.ACC_ABSTRACT
                                | Opcodes.ACC_NATIVE)) != 0
                        || "<init>".equals(method.name)
                        || "<clinit>".equals(method.name)) {
                    continue;
                }
                methods.put(node.name + "." + method.name + method.desc,
                        method);
            }
        }
        Map<String, List<String>> edges =
                new HashMap<String, List<String>>();
        Map<String, List<String>> reverse =
                new HashMap<String, List<String>>();
        Set<String> selfRecursive = new HashSet<String>();
        for (Map.Entry<String, MethodNode> e : methods.entrySet()) {
            String from = e.getKey();
            for (AbstractInsnNode insn
                    : e.getValue().instructions.toArray()) {
                if (!(insn instanceof MethodInsnNode)) continue;
                MethodInsnNode call = (MethodInsnNode) insn;
                String to = call.owner + "." + call.name + call.desc;
                if (!methods.containsKey(to)) continue;
                if (to.equals(from)) selfRecursive.add(from);
                List<String> out = edges.get(from);
                if (out == null) {
                    out = new ArrayList<String>();
                    edges.put(from, out);
                }
                if (!out.contains(to)) out.add(to);
                List<String> in = reverse.get(to);
                if (in == null) {
                    in = new ArrayList<String>();
                    reverse.put(to, in);
                }
                if (!in.contains(from)) in.add(from);
            }
        }
        // Kosaraju（迭代式，防转换线程自身栈深问题）：
        // 第一遍后序，第二遍在反图上划 SCC。
        Set<String> visited = new HashSet<String>();
        List<String> order = new ArrayList<String>();
        for (String start : methods.keySet()) {
            if (!visited.add(start)) continue;
            ArrayDeque<Object[]> stack = new ArrayDeque<Object[]>();
            stack.push(new Object[] {start, Integer.valueOf(0)});
            while (!stack.isEmpty()) {
                Object[] frame = stack.pop();
                String current = (String) frame[0];
                if (((Integer) frame[1]).intValue() == 1) {
                    order.add(current);
                    continue;
                }
                stack.push(new Object[] {current, Integer.valueOf(1)});
                List<String> out = edges.get(current);
                if (out == null) continue;
                for (String next : out) {
                    if (visited.add(next)) {
                        stack.push(new Object[] {next, Integer.valueOf(0)});
                    }
                }
            }
        }
        Set<String> assigned = new HashSet<String>();
        Set<String> guarded = new HashSet<String>(selfRecursive);
        for (int i = order.size() - 1; i >= 0; i--) {
            String start = order.get(i);
            if (!assigned.add(start)) continue;
            List<String> component = new ArrayList<String>();
            ArrayDeque<String> stack = new ArrayDeque<String>();
            stack.push(start);
            while (!stack.isEmpty()) {
                String current = stack.pop();
                component.add(current);
                List<String> in = reverse.get(current);
                if (in == null) continue;
                for (String next : in) {
                    if (assigned.add(next)) stack.push(next);
                }
            }
            if (component.size() > 1) guarded.addAll(component);
        }
        int count = 0;
        for (String key : guarded) {
            MethodNode method = methods.get(key);
            if (method != null && injectGuard(method)) count++;
        }
        return count;
    }

    /** 单方法注入 enter/exit + catch-all 出口。 */
    private static boolean injectGuard(MethodNode method) {
        try {
            LabelNode start = new LabelNode();
            LabelNode handler = new LabelNode();
            InsnList head = new InsnList();
            head.add(new MethodInsnNode(Opcodes.INVOKESTATIC,
                    "com/marcomovie/host/StackGuard", "enter", "()V",
                    false));
            head.add(start);
            method.instructions.insert(head);
            // 每个 return 前 exit（返回值已在栈上，exit 不消费栈）。
            for (AbstractInsnNode insn
                    : method.instructions.toArray()) {
                int opcode = insn.getOpcode();
                if (opcode >= Opcodes.IRETURN
                        && opcode <= Opcodes.RETURN) {
                    method.instructions.insertBefore(insn,
                            new MethodInsnNode(Opcodes.INVOKESTATIC,
                                    "com/marcomovie/host/StackGuard",
                                    "exit", "()V", false));
                }
            }
            InsnList tail = new InsnList();
            tail.add(handler);
            tail.add(new MethodInsnNode(Opcodes.INVOKESTATIC,
                    "com/marcomovie/host/StackGuard", "exit", "()V",
                    false));
            tail.add(new InsnNode(Opcodes.ATHROW));
            method.instructions.add(tail);
            // catch-all 追加在插件自有 handler 之后，优先级最低；
            // start 在 enter 之后，enter 自身抛错不重复 exit。
            method.tryCatchBlocks.add(new TryCatchBlockNode(
                    start, handler, handler, null));
            return true;
        } catch (Throwable t) {
            System.err.println("W/DexConvert: 栈守卫注入失败 "
                    + method.name + method.desc + ": " + t);
            return false;
        }
    }

    static byte[] readAll(InputStream in) throws Exception {
        try {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buffer = new byte[8192];
            int len;
            while ((len = in.read(buffer)) != -1) out.write(buffer, 0, len);
            return out.toByteArray();
        } finally {
            in.close();
        }
    }
}
