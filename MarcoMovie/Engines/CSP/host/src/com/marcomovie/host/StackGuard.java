package com.marcomovie.host;

/**
 * 递归栈深守卫：DexConvert 给递归调用环（SCC）内的方法注入
 * enter/exit。深度超限抛可捕获的 StackOverflowError，让该站
 * 报错跳过，而不是把原生栈打穿后在 Zero 信号处理路径
 * SIGABRT 拖死整个 App（AiNew/花卷 merge.y3.m.c 实测）。
 *
 * 上限按大栈执行器 64MB 估算：Zero 单帧数 KB，6000 层递归环
 * 帧已远超 ART 8MB 栈下插件的正常深度；正常深递归（JSON 树
 * 解析等，深度随数据嵌套，通常 &lt;1000）不受影响。
 * 计数只统计递归环内帧，非环调用不计数、不增开销。
 */
public final class StackGuard {

    static final int MAX_DEPTH = 6000;

    private static final ThreadLocal<int[]> DEPTH =
            new ThreadLocal<int[]>() {
                @Override protected int[] initialValue() {
                    return new int[1];
                }
            };

    private StackGuard() { }

    public static void enter() {
        int[] depth = DEPTH.get();
        if (++depth[0] > MAX_DEPTH) {
            depth[0]--;
            throw new StackOverflowError(
                    "CSP 插件递归深度超限（>" + MAX_DEPTH
                            + "），该站已隔离跳过");
        }
    }

    public static void exit() {
        DEPTH.get()[0]--;
    }
}
