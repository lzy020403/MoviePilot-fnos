# MoviePilot FPK 版本规则

给自己打包 / 升迭代用。

## 格式

`{上游去掉 v}-{迭代}`，写入 `fnos/manifest` 的 `version=`。

| 场景 | version |
| --- | --- |
| 对齐上游 `v3.3.10` 后首包 | `3.3.10-1` |
| 只改 `fnos/` 再打 | `3.3.10-2`、`3.3.10-3`… |
| 下次对齐 `v3.3.11` | 重置为 `3.3.11-1` |

- 上游段跟官方 release，不要用 bump 脚本改。
- 迭代段只表示飞牛适配发包次数。
- 文件名 / Git tag 建议一致：`moviepilot-3.3.10-1.fpk`、`v3.3.10-1`。

## 装机注意

飞牛按版本号决定能否安装/升级：**必须高于 NAS 上已装版本**。  
同号（例如别处已经打过并装了 `3.2.17-2`）会直接拒绝，与格式无关——再打请升到 `-3` 或更高。

`appcenter-cli install-fpk` 对已安装应用会提示 installed 但不覆盖文件。CLI 升级需先 `appcenter-cli uninstall moviepilot`（data-share 配置会保留），再安装新 FPK。应用中心界面「手动安装」可就地升级。

安装前可核对：

```bash
tar -xzOf moviepilot-3.3.10-1.fpk manifest | grep '^version'
```

## 自己升迭代

在 `moviepilot-fnos/`：

```powershell
node .\scripts\bump-version.js          # 例如 3.3.10-1 -> 3.3.10-2
$env:SKIP_VERSION_BUMP=1                # 打包时不改号
```

对齐新上游时先手改 manifest：

```ini
version=3.3.11-1
```

## 自己打包（简版）

```powershell
node ..\tool\ssh-helper\deploy-fpk-moviepilot.js
# 或
.\scripts\deploy-fnos.ps1
```

## 分支

- `v3`：只跟上游，不提交 `fnos/`
- `main`：飞牛适配；合并上游时保留 `fnos/`

## 历史

- `0.2.x`：早期自研序号，已废弃
