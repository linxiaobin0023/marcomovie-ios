# AI 制作源流程

制作源不放 App 端（2026-12-27 用户纠正）：用户给站点，AI 探测写规则、
脚本打包校验，App 只订阅索引导入/更新。clean-room 自研，只借鉴
「模板目录 + 打包前校验」的结构思路，不复制第三方代码/文案。

## 全流程

```
用户给站点/API
  → AI 探测接口（home/category/search/detail/play 直链）
  → 写规则：sources/templates/<模板名>/{manifest.json, source.js}
  → 本地校验/自测（preflight：manifest 字段/origin/能力/JS 语法/接口四步）
  → 打包：sources/packages/<id>.json
  → 索引发布：sources/index.json（推送等用户批准）
  → App「源仓库」订阅索引，勾选逐个静态预览确认导入；更新只下载待确认、绝不静默
  → 模拟器自测（装包后 home/search/detail/play 实按）后才算交付
```

## 1. 模板目录

每个源保留一个模板目录，是该源的源头（改规则改这里，再重新 pack）：

```
sources/templates/<模板名>/
  manifest.json   # id/name/version/author/description/network/capabilities/catalog/converted/update
  source.js       # 插件代码，只调宿主 host.fetch，module.exports 五方法
```

- `manifest.network.origins` / `mediaOrigins` / `releaseOrigins` 必须是
  精确 origin（scheme://host[:port]），无通配；接口域名必须在 origins 内，
  否则沙箱拒绝。
- `capabilities` 五项（home/category/search/detail/playback）全 true。
- `catalog.channels` 为货架分类（id/label）；只写子分类，父分类按 t
  查询常为空，不进货架。
- 短剧模板：channels 只留命中短剧关键词（微短剧/短剧/竖屏剧/竖屏/漫剧/
  动态漫/短视频剧）的分类，名称必须含「短剧」。
- 更新地址 `update.url` 只接受 https，其 origin 进 `releaseOrigins`；
  文件名与包 id 一致（`<id>.json`）。
- 包内禁止凭据：cookie/authorization/token、带 ticket 的私有参数永不入库。

## 2. AI 写规则（两种入口）

标准 MacCMS 接口直接用制作命令，探测 + 生成模板目录 + 打包一步完成：

```bash
python3 scripts/make-source.py \
  --name FFZY影视 \
  --api https://api.ffzyapi.com/api.php/provide/vod/ \
  --template film \
  --version 1.0.0 \
  --update-base https://raw.githubusercontent.com/linxiaobin0023/marcomovie-ios/main/sources/packages/ \
  --slug ffzy-film --self-test
```

- `--template film|short-drama`；短剧模板自动过滤短剧分类、名称确保含「短剧」。
- `--api` 给站点根地址时依次补标准接口路径探测；已带路径不擅自改写。
- 探测口径与 App 转换器（MacCMSPluginConverter）一致：分类/列表 → 分类
  动作（detail 优先、list 兜底）→ 搜索 → 详情直链；结构不符合明确拒绝，
  不硬生成。媒体域名按探测样本精确白名单（最多 32）；多线路平铺
  「线路名 · 集名」，集号 line*100000+ep+1，m3u8/实测可拉清单的线路优先。
- 非标准接口：AI 手写模板目录的 manifest.json + source.js（五方法
  home/category/search/detail/playback，返回形态对齐现有插件运行时），
  然后走 pack。不要把制作逻辑塞回 App。

## 3. 本地校验/自测（preflight）

```bash
# 包或模板目录均可；默认跑接口四步，--no-network 只查结构/JS
python3 scripts/make-source.py check --package sources/packages/<id>.json
python3 scripts/make-source.py check --template-dir sources/templates/ffzy-film
```

校验项：schemaVersion、manifest 必填字段与版本号格式、origin 精确性、
能力声明、channels 唯一性、短剧模板分类/名称、update.url https 与
releaseOrigins 对齐、JS 语法（本机有 node 时 `node --check`）、五方法
存在、疑似凭据拦截；接口四步 home/category/search/detail+play 直链
并报条目数。play 直链拉取失败（如地区限制 403）是警告不是错误，
但必须在报告里明示、模拟器实播确认后才分发。

## 4. 打包与索引发布

```bash
python3 scripts/make-source.py pack \
  --template-dir sources/templates/ffzy-film --self-test
# 升版：--version 1.0.1（写回模板 manifest 后打包）
```

pack 先 preflight，通过才写 `sources/packages/<id>.json` 并更新
`sources/index.json`（同 id 替换、packageUrl/updateUrl 相对索引解析）。
发布 = 提交推送到 GitHub 后 App 填索引地址
`https://raw.githubusercontent.com/linxiaobin0023/marcomovie-ios/main/sources/index.json`
订阅；推送等用户批准，入库前确认包内无凭据。升版时提高模板
manifest 与索引中的 version，覆盖同名包文件；App 自动检查只下载到
待确认区，用户预览确认才升级，可回滚。

## 5. 模拟器自测（交付门槛）

脚本自测通过不等于交付。Mac 串行模拟器装最新版后：

1. 源管理 → + → 源仓库页面可打开（或用插件导入文件/容器拷贝装包，
   报告里写明方法）。
2. 两包分别 home（货架条目）/ search（搜样本标题）/ detail（选集）/
   play（首集直链起播或明示地区限制）全链路实按截图。
3. 相关单测（含转换器/索引类）通过。

## 自检清单（每个新源逐项过）

- [ ] 接口是公开接口，包内无 cookie/token/ticket 等凭据
- [ ] 模板目录保留在 sources/templates/<模板名>/，manifest 与 source.js 一致
- [ ] origins/mediaOrigins/releaseOrigins 全精确、无通配，API origin 已声明
- [ ] channels 只含子分类；短剧模板只含短剧分类且名称含「短剧」
- [ ] version 合法；update.url 为 https 且指向 <id>.json
- [ ] check 四步通过并记录条目数；play 警告已明示原因
- [ ] pack 后 packages/<id>.json 与 index.json 条目一致（id/name/version/kind）
- [ ] 模拟器装包全链路实按截图；未验项明示
- [ ] 踩到的新坑追加到 docs/source-lessons.md
- [ ] 推送/发布等用户批准，不擅自推送

## 制源教训

追加位置：`docs/source-lessons.md`（一坑一条：现象/根因/规则）。
动手制源前先扫该文件与本流程的自检清单。
