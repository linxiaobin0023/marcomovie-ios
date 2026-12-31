# 自有源仓库说明（sources/）

缤果TV 不在主 App 公开仓库内置或提交真实第三方内容源包；本目录只保留索引格式示例（`index.example.json`）与格式说明。

如需自建私有/独立源仓库，可用 `scripts/make-source.py` 在独立目录或独立仓库制作并托管到 HTTPS 静态站点，随后在 App 内「源仓库」填入索引地址批量导入与检查更新。

## 独立源仓库建议结构

- `templates/<模板名>/{manifest.json,source.js}` — 每个源的模板目录（源头，改规则改这里再 pack）
- `index.json` — 源仓库索引（App 订阅入口）
- `packages/<id>.json` — 打包产物（`make-source.py pack` 生成）
- `index.example.json` — 索引格式示例

## 索引格式

```json
{
  "schemaVersion": 1,
  "name": "我的源仓库",
  "sources": [
    {
      "id": "local.converted.xxxx",
      "name": "示例源",
      "version": "1.0.0",
      "kind": "film",
      "description": "一句话说明",
      "packageUrl": "packages/local.converted.xxxx.json",
      "updateUrl": "packages/local.converted.xxxx.json"
    }
  ]
}
```

- `packageUrl` / `updateUrl` 可写相对路径，按索引地址解析；也可写完整 https 地址（http 与私网地址一律拒绝）。
- 更新机制：包内 manifest 声明 `update.url`（https）+ `network.releaseOrigins` 后，
  App 自动检查只下载到待确认区，绝不静默安装，用户预览确认才升级，可回滚。
- 发布新版：改模板目录后 `make-source.py pack --version <新版>`，覆盖包文件并同步索引 version。

## 纪律

- 真实第三方源站地址、生成的插件包、带 ticket / 私有参数的链接一律不进主 App 公开仓库。
- 制源前先扫 `docs/source-lessons.md`，避免重复踩坑。
