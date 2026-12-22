package com.marcomovie.host;

import com.googlecode.d2j.DexConstants;
import com.googlecode.d2j.Proto;
import com.googlecode.d2j.dex.ClassVisitorFactory;
import com.googlecode.d2j.node.DexClassNode;
import com.googlecode.d2j.node.DexFieldNode;
import com.googlecode.d2j.node.DexFileNode;
import com.googlecode.d2j.node.DexMethodNode;
import com.googlecode.d2j.node.insn.ConstStmtNode;
import com.googlecode.d2j.node.insn.DexStmtNode;
import com.googlecode.d2j.reader.DexFileReader;

import org.objectweb.asm.ClassReader;
import org.objectweb.asm.ClassVisitor;
import org.objectweb.asm.MethodVisitor;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.tree.ClassNode;

import java.io.Closeable;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Enumeration;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.jar.JarEntry;
import java.util.jar.JarFile;
import java.util.zip.ZipEntry;

/**
 * 按需单类 DEX 加载器（Phase 2 核心突破）：
 *
 * 取代“全包 3,900+ 类先全量 dex2jar 转完（Zero 解释下 126~189s）再建 Spider”的架构：
 *   1. 初始化仅执行 SKIP_CODE 头文件扫描（几十毫秒），构建全包类索引、继承层级、字段泛型签名、
 *      内部类映射与精确 TypeToken 候选集；
 *   2. 仅当某个 Spider 实际引用到某个类时，findClass(name) 才用 DexFileReader.accept(v, classIdx)
 *      单类解析 -> CompatibleDexReader.restoreSingleClass -> InMemoryDex2Asm.convertClass ->
 *      DexConvert.rewriteSingleClass，并将产物原子落盘至 lazy-classes-<ver>/<internal>.class；
 *   3. 二次启动/同类复用直接命中磁盘 .class 缓存（<1ms/类），首站冷启从 ~160s 降至 ~1~3s。
 */
final class LazyDexClassLoader extends ClassLoader implements Closeable {

    private static final class ClassLocation {
        final int dexIdx;
        final int classIdx;
        ClassLocation(int dexIdx, int classIdx) {
            this.dexIdx = dexIdx;
            this.classIdx = classIdx;
        }
    }

    private final File sourceFile;
    private final File cacheDir;
    private final Object dexLock = new Object();
    private final List<DexFileReader> readers = new ArrayList<DexFileReader>();
    private final List<Integer> dexVersions = new ArrayList<Integer>();
    private final List<Object> clzMaps = new ArrayList<Object>();
    private final Map<String, ClassLocation> classIndex = new HashMap<String, ClassLocation>();
    /** DEX 描述符("Lcom/foo/Bar;") -> 直接父类 DEX 描述符。 */
    private final Map<String, String> dexSuperOf = new HashMap<String, String>();
    /** DEX 描述符 -> 声明的 <init> Proto 列表。 */
    private final Map<String, List<Proto>> dexInitProtos = new HashMap<String, List<Proto>>();
    /** DEX 内非接口类集合（DEX 描述符）。 */
    private final Set<String> dexClassSet = new HashSet<String>();
    private final DexConvert.Hierarchy hierarchy = new DexConvert.Hierarchy();
    private final CompatibleDexReader.DexHierarchyLookup headerLookup;
    private final DexConvert.InMemoryDex2Asm translator = new DexConvert.InMemoryDex2Asm();

    /** 跨类按需构造器需求：DEX 阶段(DEX 描述符 -> Proto 集) 与 ASM 阶段(内部名 -> desc 集)。 */
    private final ConcurrentHashMap<String, Set<Proto>> neededDexCtors =
            new ConcurrentHashMap<String, Set<Proto>>();
    private final ConcurrentHashMap<String, Set<String>> neededAsmCtors =
            new ConcurrentHashMap<String, Set<String>>();
    /** 合成类（$mmTypeToken* / $mmImpl）内存字节缓存。 */
    private final ConcurrentHashMap<String, byte[]> synthesizedClasses =
            new ConcurrentHashMap<String, byte[]>();
    /** 已在本次会话中通过单类转译产出的类数量（供日志/基准测试观测）。 */
    private volatile int convertedCount = 0;
    private volatile int cacheHitCount = 0;
    private volatile long initMs;
    /** 延迟 DEX 头文件索引：热启动命中磁盘 .class 缓存时完全跳过 2.8s 的 Zero 头文件扫描。 */
    private volatile boolean dexIndexed = false;
    private final Set<String> persistedKnownNames;
    /** 源 jar 非 dex 资源名集合（用于 assets/* 快速查询）。 */
    private final Set<String> resourceNames = new HashSet<String>();
    private final List<String> dexEntryNames = new ArrayList<String>();
    private volatile JarFile resourceJar;

    LazyDexClassLoader(File sourceFile, File cacheDir, ClassLoader parent) throws Exception {
        super(parent);
        long t0 = System.currentTimeMillis();
        this.sourceFile = sourceFile;
        this.cacheDir = cacheDir;
        if (!cacheDir.exists()) cacheDir.mkdirs();

        if (!DexConvert.isRawDex(sourceFile)) {
            JarFile jar = new JarFile(sourceFile);
            this.resourceJar = jar;
            Enumeration<JarEntry> en = jar.entries();
            while (en.hasMoreElements()) {
                JarEntry entry = en.nextElement();
                String name = entry.getName();
                if (entry.isDirectory()) continue;
                if (name.matches("classes[0-9]*\\.dex")) {
                    dexEntryNames.add(name);
                } else {
                    resourceNames.add(name);
                }
            }
            Collections.sort(dexEntryNames);
        }

        this.headerLookup = new CompatibleDexReader.DexHierarchyLookup() {
            @Override public String superClassOf(String classDesc) {
                return dexSuperOf.get(classDesc);
            }

            @Override public boolean isDexClass(String classDesc) {
                return dexClassSet.contains(classDesc);
            }

            @Override public List<Proto> declaredInitProtos(String classDesc) {
                List<Proto> list = dexInitProtos.get(classDesc);
                return list == null ? Collections.<Proto>emptyList() : list;
            }

            @Override public boolean isMissingOrTrivialInit(String classDesc, Proto proto, String targetAncestor) {
                List<Proto> list = dexInitProtos.get(classDesc);
                boolean hasSame = false;
                if (list != null) {
                    String want = proto.getDesc();
                    for (Proto p : list) {
                        if (want.equals(p.getDesc())) {
                            hasSame = true;
                            break;
                        }
                    }
                }
                if (!hasSame) return true;
                String internal = DexConvert.Hierarchy.dexDescToInternal(classDesc);
                ClassLocation loc = internal == null ? null : classIndex.get(internal);
                if (loc == null) return false;
                DexClassNode dcn = readSingleDexClassLocked(loc);
                if (dcn == null || dcn.methods == null) return false;
                String want = proto.getDesc();
                for (DexMethodNode m : dcn.methods) {
                    if ("<init>".equals(m.method.getName()) && want.equals(m.method.getDesc())) {
                        return CompatibleDexReader.isTrivialForwardInitLazy(
                                m, dcn.superClass, targetAncestor, this);
                    }
                }
                return true;
            }
        };

        // 跨类构造器需求必须跨进程持久化：类字节依赖登记上下文
        // （如 e0.k 转译时登记 q0.d 需补 ()V 转发构造器，q0.d 若在
        // 无登记的会话里单独转译并落盘，缓存字节缺该构造器，重启后
        // 调用方缓存命中不再登记，实例化必 NoSuchMethodError）。
        loadPersistedNeededCtors();

        // 优先加载已持久化的类名清单（<5ms），命中缓存类与缺失探测类（如 InitOrigin）均零 DEX 扫描。
        Set<String> loadedNames = loadPersistedClassNames();
        this.persistedKnownNames = loadedNames;
        if (loadedNames == null) {
            synchronized (dexLock) {
                ensureDexIndexedLocked();
            }
        }
        this.initMs = System.currentTimeMillis() - t0;
        System.err.println("I/LazyDexClassLoader: ready in " + initMs + "ms"
                + " (deferred=" + (!dexIndexed)
                + ", knownNames=" + (loadedNames != null ? loadedNames.size() : classIndex.size())
                + ") jar=" + sourceFile.getName());
    }

    private void ensureDexIndexedLocked() {
        if (dexIndexed) return;
        long t0 = System.currentTimeMillis();
        try {
            List<byte[]> dexBlobs = new ArrayList<byte[]>();
            if (DexConvert.isRawDex(sourceFile)) {
                dexBlobs.add(DexConvert.readAll(new FileInputStream(sourceFile)));
            } else {
                JarFile jar = this.resourceJar;
                if (jar == null) {
                    jar = new JarFile(sourceFile);
                    this.resourceJar = jar;
                }
                for (String dexName : dexEntryNames) {
                    ZipEntry ze = jar.getEntry(dexName);
                    if (ze != null) {
                        dexBlobs.add(DexConvert.readAll(jar.getInputStream(ze)));
                    }
                }
            }

            List<String> typeTokenCandidates = new ArrayList<String>();
            for (int dexIdx = 0; dexIdx < dexBlobs.size(); dexIdx++) {
                DexFileReader reader = new DexFileReader(dexBlobs.get(dexIdx));
                readers.add(reader);
                dexVersions.add(Integer.valueOf(reader.getDexVersion()));

                List<String> names = reader.getClassNames();
                for (int i = 0; i < names.size(); i++) {
                    String desc = names.get(i);
                    String internal = DexConvert.Hierarchy.dexDescToInternal(desc);
                    if (internal != null && !classIndex.containsKey(internal)) {
                        classIndex.put(internal, new ClassLocation(dexIdx, i));
                    }
                }

                DexFileNode headerNode = new DexFileNode();
                reader.accept(headerNode,
                        DexFileReader.SKIP_CODE
                                | DexFileReader.SKIP_DEBUG
                                | DexFileReader.SKIP_FIELD_CONSTANT
                                | DexFileReader.IGNORE_READ_EXCEPTION);
                clzMaps.add(DexConvert.InMemoryDex2Asm.collectClzInfoOpaque(headerNode));

                if (headerNode.clzs != null) {
                    for (DexClassNode dcn : headerNode.clzs) {
                        hierarchy.addDexHeaderClass(dcn);
                        if ((dcn.access & DexConstants.ACC_INTERFACE) == 0
                                && !dexClassSet.contains(dcn.className)) {
                            dexClassSet.add(dcn.className);
                            dexSuperOf.put(dcn.className, dcn.superClass);
                            List<Proto> inits = new ArrayList<Proto>();
                            if (dcn.methods != null) {
                                for (DexMethodNode m : dcn.methods) {
                                    if ("<init>".equals(m.method.getName())) {
                                        inits.add(m.method.getProto());
                                    }
                                }
                            }
                            dexInitProtos.put(dcn.className, inits);
                            if (looksLikeShadedTypeToken(dcn)) {
                                String internal = DexConvert.Hierarchy.dexDescToInternal(dcn.className);
                                if (internal != null) typeTokenCandidates.add(internal);
                            }
                        }
                    }
                }
            }

            for (String cand : typeTokenCandidates) {
                if (verifyShadedTypeToken(cand)) {
                    hierarchy.typeTokenClasses.add(cand);
                }
            }
            dexIndexed = true;
            savePersistedClassNames(classIndex.keySet());
            System.err.println("I/LazyDexClassLoader: indexed " + classIndex.size()
                    + " classes (" + dexBlobs.size() + " dex) in "
                    + (System.currentTimeMillis() - t0) + "ms jar=" + sourceFile.getName());
        } catch (Exception e) {
            throw new RuntimeException("LazyDexClassLoader index failed: " + e, e);
        }
    }

    private Set<String> loadPersistedClassNames() {
        File namesFile = new File(cacheDir, "indexed-names.txt");
        if (!namesFile.isFile() || namesFile.length() == 0) return null;
        try {
            String text = new String(Files.readAllBytes(namesFile.toPath()), StandardCharsets.UTF_8);
            String[] lines = text.split("\n");
            Set<String> set = new HashSet<String>(lines.length * 2);
            for (String line : lines) {
                if (!line.isEmpty()) set.add(line);
            }
            return set.isEmpty() ? null : set;
        } catch (Exception e) {
            return null;
        }
    }

    private void savePersistedClassNames(Set<String> names) {
        if (names == null || names.isEmpty()) return;
        StringBuilder sb = new StringBuilder(names.size() * 40);
        for (String n : names) {
            sb.append(n).append('\n');
        }
        writeCacheAtomic(new File(cacheDir, "indexed-names.txt"),
                sb.toString().getBytes(StandardCharsets.UTF_8));
    }

    /** 判断该 jar/dex 是否适合走 LazyDexClassLoader（含 classes*.dex 且不含预编译 .class）。 */
    static boolean isRawDexJar(File file) {
        if (file == null || !file.isFile()) return false;
        if (DexConvert.isRawDex(file)) return true;
        JarFile jar = null;
        try {
            jar = new JarFile(file);
            boolean hasDex = false;
            boolean hasClass = false;
            Enumeration<JarEntry> en = jar.entries();
            while (en.hasMoreElements()) {
                String name = en.nextElement().getName();
                if (!hasDex && name.matches("classes[0-9]*\\.dex")) hasDex = true;
                if (!hasClass && name.endsWith(".class")) hasClass = true;
                if (hasClass) return false;
            }
            return hasDex;
        } catch (Exception e) {
            return false;
        } finally {
            if (jar != null) try { jar.close(); } catch (Exception ignored) { }
        }
    }

    int getConvertedCount() { return convertedCount; }
    int getCacheHitCount() { return cacheHitCount; }
    int getTotalIndexedClasses() { return classIndex.size(); }
    long getInitMs() { return initMs; }

    @Override protected Class<?> loadClass(String name, boolean resolve)
            throws ClassNotFoundException {
        try {
            return super.loadClass(name, resolve);
        } catch (SpiderHost.TrackedClassNotFoundException e) {
            throw e;
        } catch (ClassNotFoundException e) {
            if (!SpiderHost.isSuppressingMissing()) {
                SpiderHost.recordMissing("class", name);
                throw new SpiderHost.TrackedClassNotFoundException(name, e);
            }
            throw e;
        }
    }

    @Override protected Class<?> findClass(String name) throws ClassNotFoundException {
        String internal = name.replace('.', '/');

        // 1. 合成类（$mmTypeToken* / $mmImpl）内存优先，其次磁盘缓存
        byte[] synth = synthesizedClasses.get(internal);
        if (synth != null) {
            return defineClass(name, synth, 0, synth.length);
        }

        // 2. 磁盘缓存：有跨类构造器需求时先校验缓存字节确实含全部
        //    需求构造器（旧会话无登记上下文转译的缓存会缺失），
        //    缺失或 define 失败都删缓存回退单类重转，不抛错掩盖真因。
        File cachedFile = cacheFileFor(internal);
        if (cachedFile.isFile() && cachedFile.length() > 0) {
            try {
                byte[] cachedBytes = Files.readAllBytes(cachedFile.toPath());
                if (cachedBytesSatisfyNeededCtors(internal, cachedBytes)) {
                    cacheHitCount++;
                    return defineClass(name, cachedBytes, 0, cachedBytes.length);
                }
                deleteQuietly(cachedFile);
            } catch (IOException ignored) {
                // 缓存读取失败则回退重新单类转换
            } catch (LinkageError defineFailed) {
                Class<?> already = findLoadedClass(name);
                if (already != null) return already;
                deleteQuietly(cachedFile);
                System.err.println("W/LazyDexClassLoader: cached define failed, "
                        + "reconvert " + name + ": " + defineFailed);
            }
        }

        // 3. 热启动负缓存快速判断：类不在已持久化类名表内时直接抛 ClassNotFoundException，避免触发 DEX 扫描
        if (!dexIndexed && persistedKnownNames != null && !persistedKnownNames.contains(internal)) {
            throw new ClassNotFoundException(name);
        }

        // 4. 首次磁盘缓存未命中时按需完成 DEX 头文件扫描与单类转译
        byte[] classBytes;
        synchronized (dexLock) {
            Class<?> already = findLoadedClass(name);
            if (already != null) return already;
            ensureDexIndexedLocked();
            ClassLocation loc = classIndex.get(internal);
            if (loc == null) {
                throw new ClassNotFoundException(name);
            }
            classBytes = convertSingleClassLocked(internal, loc);
        }
        if (classBytes == null) {
            throw new ClassNotFoundException(name);
        }
        return defineClass(name, classBytes, 0, classBytes.length);
    }

    @Override protected URL findResource(String name) {
        if (resourceJar == null || name == null) return null;
        String normalized = name.startsWith("/") ? name.substring(1) : name;
        if (!resourceNames.contains(normalized)) return null;
        try {
            String base = sourceFile.toURI().toURL().toExternalForm();
            return new URL("jar:" + base + "!/" + normalized);
        } catch (Exception e) {
            return null;
        }
    }

    @Override public InputStream getResourceAsStream(String name) {
        InputStream fromParent = getParent() != null ? getParent().getResourceAsStream(name) : null;
        if (fromParent != null) return fromParent;
        JarFile jar = this.resourceJar;
        if (jar == null || name == null) return null;
        String normalized = name.startsWith("/") ? name.substring(1) : name;
        if (!resourceNames.contains(normalized)) return null;
        try {
            ZipEntry entry = jar.getEntry(normalized);
            return entry == null ? null : jar.getInputStream(entry);
        } catch (IOException e) {
            return null;
        }
    }

    @Override public void close() {
        JarFile jar = this.resourceJar;
        this.resourceJar = null;
        if (jar != null) {
            try { jar.close(); } catch (Exception ignored) { }
        }
    }

    // ---- 内部单类转换 ----

    private byte[] convertSingleClassLocked(String internal, ClassLocation loc) {
        DexClassNode dcn = readSingleDexClassLocked(loc);
        if (dcn == null) return null;

        int dexNeededBefore = totalCtorMapSize(neededDexCtors);
        int asmNeededBefore = totalCtorMapSize(neededAsmCtors);

        CompatibleDexReader.restoreSingleClass(dcn, headerLookup, neededDexCtors);

        final ClassNode[] holder = new ClassNode[1];
        int dexVer = dexVersions.get(loc.dexIdx).intValue();
        Object clzMap = clzMaps.get(loc.dexIdx);
        translator.convertClassWithOpaqueClzMap(dexVer, dcn, new ClassVisitorFactory() {
            @Override public ClassVisitor create(String className) {
                ClassNode cn = new ClassNode(Opcodes.ASM9);
                holder[0] = cn;
                return cn;
            }
        }, clzMap);

        ClassNode cn = holder[0];
        if (cn == null) return null;

        // 同步所有已登记的 DEX 阶段构造器至 ASM neededAsmCtors，确保两套机制完全对齐。
        String selfDesc = "L" + internal + ";";
        Set<Proto> dexReqs = neededDexCtors.get(selfDesc);
        if (dexReqs != null && !dexReqs.isEmpty()) {
            Set<String> asmSet = getOrCreateAsmCtorSet(internal);
            synchronized (dexReqs) {
                for (Proto p : dexReqs) {
                    synchronized (asmSet) {
                        asmSet.add(p.getDesc());
                    }
                }
            }
        }

        Map<String, byte[]> newSynthesized = new LinkedHashMap<String, byte[]>();
        byte[] bytes = DexConvert.rewriteSingleClass(cn, hierarchy, newSynthesized, neededAsmCtors);
        convertedCount++;

        // 写出合成类（$mmTypeToken* / $mmImpl）到内存和磁盘缓存
        for (Map.Entry<String, byte[]> e : newSynthesized.entrySet()) {
            synthesizedClasses.put(e.getKey(), e.getValue());
            writeCacheAtomic(cacheFileFor(e.getKey()), e.getValue());
        }
        // 本类写盘缓存（若本类曾有待补构造器，写完已生效，标记为无额外未写盘需求）
        writeCacheAtomic(cacheFileFor(internal), bytes);

        // 若本类向其他尚未加载的类新登记了构造器，清理那些目标类的旧磁盘缓存以便下次加载时重转补齐。
        if (totalCtorMapSize(neededDexCtors) > dexNeededBefore) {
            for (String desc : neededDexCtors.keySet()) {
                String targetInternal = DexConvert.Hierarchy.dexDescToInternal(desc);
                if (targetInternal != null && !targetInternal.equals(internal)) {
                    deleteQuietly(cacheFileFor(targetInternal));
                }
            }
        }
        if (totalCtorMapSize(neededAsmCtors) > asmNeededBefore) {
            for (String targetInternal : neededAsmCtors.keySet()) {
                if (!targetInternal.equals(internal)) {
                    deleteQuietly(cacheFileFor(targetInternal));
                }
            }
        }
        // 新登记的跨类构造器需求落盘，下一进程加载目标类时据此
        // 校验/重转缓存，避免无上下文转译的毒化缓存跨重启复活。
        if (totalCtorMapSize(neededDexCtors) > dexNeededBefore
                || totalCtorMapSize(neededAsmCtors) > asmNeededBefore) {
            persistNeededCtors();
        }
        return bytes;
    }

    private DexClassNode readSingleDexClassLocked(ClassLocation loc) {
        DexFileReader reader = readers.get(loc.dexIdx);
        DexFileNode single = new DexFileNode();
        reader.accept(single, loc.classIdx, DexFileReader.IGNORE_READ_EXCEPTION);
        if (single.clzs == null || single.clzs.isEmpty()) return null;
        return single.clzs.get(0);
    }

    private boolean looksLikeShadedTypeToken(DexClassNode dcn) {
        if (dcn.fields == null || dcn.fields.size() < 2 || dcn.fields.size() > 6) return false;
        boolean hasTypeField = false;
        boolean hasClassField = false;
        for (DexFieldNode f : dcn.fields) {
            String t = f.field.getType();
            if ("Ljava/lang/reflect/Type;".equals(t)) hasTypeField = true;
            else if ("Ljava/lang/Class;".equals(t)) hasClassField = true;
        }
        return hasTypeField && hasClassField;
    }

    private boolean verifyShadedTypeToken(String internal) {
        ClassLocation loc = classIndex.get(internal);
        if (loc == null) return false;
        DexClassNode dcn = readSingleDexClassLocked(loc);
        if (dcn == null || dcn.methods == null) return false;
        for (DexMethodNode m : dcn.methods) {
            if (!"<init>".equals(m.method.getName())
                    || m.codeNode == null || m.codeNode.stmts == null) {
                continue;
            }
            for (DexStmtNode stmt : m.codeNode.stmts) {
                if (stmt instanceof ConstStmtNode) {
                    Object v = ((ConstStmtNode) stmt).value;
                    if (v instanceof String
                            && ((String) v).contains("Must only create direct subclasses of TypeToken")) {
                        return true;
                    }
                }
            }
        }
        return false;
    }

    /** 缓存字节是否含本类全部已登记（本会话+持久化）需求构造器。 */
    private boolean cachedBytesSatisfyNeededCtors(String internal, byte[] bytes) {
        Set<String> wanted = new HashSet<String>();
        Set<String> asmSet = neededAsmCtors.get(internal);
        if (asmSet != null) {
            synchronized (asmSet) {
                wanted.addAll(asmSet);
            }
        }
        Set<Proto> dexSet = neededDexCtors.get("L" + internal + ";");
        if (dexSet != null) {
            synchronized (dexSet) {
                for (Proto p : dexSet) wanted.add(p.getDesc());
            }
        }
        if (wanted.isEmpty()) return true;
        final Set<String> declared = new HashSet<String>();
        try {
            new ClassReader(bytes).accept(new ClassVisitor(Opcodes.ASM9) {
                @Override public MethodVisitor visitMethod(int access, String mName,
                        String descriptor, String signature, String[] exceptions) {
                    if ("<init>".equals(mName)) declared.add(descriptor);
                    return null;
                }
            }, ClassReader.SKIP_CODE | ClassReader.SKIP_DEBUG | ClassReader.SKIP_FRAMES);
        } catch (Throwable parseFailed) {
            return false;
        }
        return declared.containsAll(wanted);
    }

    private File neededCtorsFile() {
        return new File(cacheDir, "needed-ctors.txt");
    }

    /** 持久化全部跨类构造器需求（internal<TAB>desc 每行一条，整表原子重写）。 */
    private void persistNeededCtors() {
        Map<String, Set<String>> all = new HashMap<String, Set<String>>();
        for (Map.Entry<String, Set<String>> e : neededAsmCtors.entrySet()) {
            Set<String> set = all.get(e.getKey());
            if (set == null) {
                set = new HashSet<String>();
                all.put(e.getKey(), set);
            }
            synchronized (e.getValue()) {
                set.addAll(e.getValue());
            }
        }
        for (Map.Entry<String, Set<Proto>> e : neededDexCtors.entrySet()) {
            String internal = DexConvert.Hierarchy.dexDescToInternal(e.getKey());
            if (internal == null) continue;
            Set<String> set = all.get(internal);
            if (set == null) {
                set = new HashSet<String>();
                all.put(internal, set);
            }
            synchronized (e.getValue()) {
                for (Proto p : e.getValue()) set.add(p.getDesc());
            }
        }
        if (all.isEmpty()) return;
        List<String> lines = new ArrayList<String>();
        for (Map.Entry<String, Set<String>> e : all.entrySet()) {
            for (String desc : e.getValue()) {
                lines.add(e.getKey() + "\t" + desc);
            }
        }
        Collections.sort(lines);
        StringBuilder sb = new StringBuilder();
        for (String line : lines) sb.append(line).append('\n');
        writeCacheAtomic(neededCtorsFile(),
                sb.toString().getBytes(StandardCharsets.UTF_8));
    }

    private void loadPersistedNeededCtors() {
        File file = neededCtorsFile();
        if (!file.isFile() || file.length() == 0) return;
        try {
            String text = new String(Files.readAllBytes(file.toPath()),
                    StandardCharsets.UTF_8);
            int loaded = 0;
            for (String line : text.split("\n")) {
                int tab = line.indexOf('\t');
                if (tab <= 0 || tab == line.length() - 1) continue;
                String internal = line.substring(0, tab);
                String desc = line.substring(tab + 1);
                Proto proto = protoFromDesc(desc);
                if (proto == null) continue;
                Set<String> asmSet = getOrCreateAsmCtorSet(internal);
                synchronized (asmSet) {
                    asmSet.add(desc);
                }
                String classDesc = "L" + internal + ";";
                Set<Proto> dexSet = neededDexCtors.get(classDesc);
                if (dexSet == null) {
                    Set<Proto> created = new HashSet<Proto>();
                    Set<Proto> raced = neededDexCtors.putIfAbsent(classDesc, created);
                    dexSet = raced != null ? raced : created;
                }
                synchronized (dexSet) {
                    dexSet.add(proto);
                }
                loaded++;
            }
            if (loaded > 0) {
                System.err.println("I/LazyDexClassLoader: loaded " + loaded
                        + " persisted needed ctors jar=" + sourceFile.getName());
            }
        } catch (Exception ignored) {
            // 需求表损坏时保持原行为（靠缓存版本升级兜底失效毒化条目）
        }
    }

    /** 方法描述符 "(Ljava/lang/String;I)V" -> Proto；解析失败返回 null。 */
    private static Proto protoFromDesc(String desc) {
        if (desc == null || !desc.startsWith("(")) return null;
        int close = desc.indexOf(')');
        if (close < 0 || close == desc.length() - 1) return null;
        List<String> params = new ArrayList<String>();
        int i = 1;
        while (i < close) {
            int start = i;
            while (i < close && desc.charAt(i) == '[') i++;
            if (i >= close) return null;
            if (desc.charAt(i) == 'L') {
                int semi = desc.indexOf(';', i);
                if (semi < 0 || semi >= close) return null;
                i = semi + 1;
            } else {
                i++;
            }
            params.add(desc.substring(start, i));
        }
        return new Proto(params.toArray(new String[0]), desc.substring(close + 1));
    }

    private boolean hasExtraCtors(String internal) {
        Set<String> asmSet = neededAsmCtors.get(internal);
        if (asmSet != null && !asmSet.isEmpty()) return true;
        Set<Proto> dexSet = neededDexCtors.get("L" + internal + ";");
        return dexSet != null && !dexSet.isEmpty();
    }

    private Set<String> getOrCreateAsmCtorSet(String internal) {
        Set<String> set = neededAsmCtors.get(internal);
        if (set == null) {
            Set<String> created = new HashSet<String>();
            Set<String> raced = neededAsmCtors.putIfAbsent(internal, created);
            set = raced != null ? raced : created;
        }
        return set;
    }

    private static int totalCtorMapSize(Map<String, ? extends Set<?>> map) {
        int total = 0;
        for (Set<?> s : map.values()) {
            total += s.size();
        }
        return total;
    }

    /**
     * 大小写绝对安全的缓存路径：ProGuard/R8 混淆包常同时存在 merge/A/p0 与 merge/A/P0，
     * 在 macOS/模拟器大小写不敏感 APFS 上直接用类名作文件名会互相覆盖导致 wrong name 错误。
     * 按类名 UTF-8 MD5 分两级目录（xx/<md5>.class）既杜绝撞名又避免深层目录创建开销。
     */
    private File cacheFileFor(String internal) {
        String hex = md5Hex(internal);
        return new File(new File(cacheDir, hex.substring(0, 2)), hex + ".class");
    }

    private static String md5Hex(String text) {
        try {
            MessageDigest md = MessageDigest.getInstance("MD5");
            byte[] digest = md.digest(text.getBytes(StandardCharsets.UTF_8));
            char[] hexChars = new char[digest.length * 2];
            final char[] digits = "0123456789abcdef".toCharArray();
            for (int i = 0; i < digest.length; i++) {
                int v = digest[i] & 0xFF;
                hexChars[i * 2] = digits[v >>> 4];
                hexChars[i * 2 + 1] = digits[v & 0x0F];
            }
            return new String(hexChars);
        } catch (Exception e) {
            return Integer.toHexString(text.hashCode());
        }
    }

    private static void writeCacheAtomic(File target, byte[] bytes) {
        try {
            File parent = target.getParentFile();
            if (parent != null && !parent.exists()) parent.mkdirs();
            File tmp = new File(parent, target.getName() + ".tmp");
            FileOutputStream fos = new FileOutputStream(tmp);
            try {
                fos.write(bytes);
            } finally {
                fos.close();
            }
            try {
                Files.move(tmp.toPath(), target.toPath(),
                        StandardCopyOption.REPLACE_EXISTING,
                        StandardCopyOption.ATOMIC_MOVE);
            } catch (Exception atomicFailed) {
                Files.move(tmp.toPath(), target.toPath(),
                        StandardCopyOption.REPLACE_EXISTING);
            }
        } catch (Exception ignored) {
            // 写盘缓存失败不影响内存 defineClass
        }
    }

    private static void deleteQuietly(File file) {
        try {
            if (file.isFile()) file.delete();
        } catch (Exception ignored) { }
    }
}
