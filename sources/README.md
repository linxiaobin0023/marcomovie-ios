# 自有源仓库（sources/）

缤果TV 自有源的分发目录。制作源不放 App 端，由 AI 按
`docs/AI制作源流程.md` 用 `scripts/make-source.py` 制作；推送到 GitHub 后，
App 内「源仓库」填索引地址即可批量导入与检查更新。

## 结构

- `templates/<模板名>/{manifest.json,source.js}` — 每个源的模板目录（源头，改规则改这里再 pack）
- `index.json` — 源仓库索引（App 订阅入口）
- `packages/<id>.json` — 打包产物（make-source.py pack 生成）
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

- `packageUrl` / `updateUrl` 可写相对路径，按索引地址解析；也可写完整 https 地址。
- 更新机制：包内 manifest 声明 `update.url`（https）+ `network.releaseOrigins` 后，
  App 自动检查只下载到待确认区，绝不静默安装，用户预览确认才升级，可回滚。
- 发布新版：改模板目录后 `make-source.py pack --version <新版>`，覆盖包文件并同步索引 version。

## 纪律

- 不放带 ticket / 私有参数的链接；包内接口地址为公开接口才可入库。
- 推送等用户批准卡；仓库公开性由用户决定，入库前确认包内无凭据。
