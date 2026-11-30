# Reality — 3x-ui + REALITY 一键部署

在 Ubuntu 22.04 / 24.04 / Debian 12 VPS 上，用一条命令完成：

- Nginx 静态站（默认三套原创模板：厨房换算、桌面整理手册、读书笔记站）
- Let's Encrypt 证书签发与自动续期（HTTP-01 webroot）
- UFW 防火墙（自动识别并保留 SSH 端口，带 5 分钟回滚保护）
- 3x-ui 面板（固定版本、强随机密码、面板 HTTPS、公网 7777）
- 自动创建一条 `VLESS + TCP(RAW) + REALITY` 入站和首位客户端
- 输出可导入的 `vless://` 节点链接，凭据仅 root 可读

## 一键启动

复制下面命令到 VPS 终端执行。脚本会先下载到独立临时文件，下载成功后才启动菜单，退出后自动清理临时文件。

```bash
TMP=$(mktemp /tmp/reality.XXXXXX.sh) && \
curl -fsSL "https://raw.githubusercontent.com/rainbowgag/Reality/main/reality.sh" -o "$TMP" && \
sudo bash "$TMP"; rc=$?; rm -f "$TMP"; exit $rc
```

> 发布后请核对上面 `main` 是否为仓库实际默认分支，并把 Raw 地址改为最终发布位置。

启动后显示菜单：

```text
  1. 安装
  2. 删除
  0. 退出
```

选择 `1` 安装，按提示输入网站域名和 ACME 联系邮箱。也可用环境变量跳过交互：

```bash
REALITY_DOMAIN=api.example.com REALITY_EMAIL=you@example.com REALITY_THEME=kitchen sudo -E bash reality.sh install
```

## 域名与网络要求

- 域名的 A 记录必须解析到本 VPS 公网 IPv4；使用 Cloudflare 时请改为「仅 DNS / 灰色云朵」，不要开代理。
- 云控制台安全组需放行 `80/tcp`、`443/tcp`、`7777/tcp`。
- 建议 `443` 用于 REALITY 入站，`80` 用于 HTTP-01 验证，`7777` 用于 3x-ui 面板。
- 支持 `amd64` 与 `arm64`；脚本会按实际架构下载官方发行包。

## 端口与产物

| 端口 | 用途 |
| --- | --- |
| 自动识别 SSH | 保留当前 SSH 访问 |
| 80/tcp | Nginx HTTP-01 验证与 HTTPS 跳转 |
| 443/tcp | 3x-ui 管理的 Xray REALITY 入站 |
| 7777/tcp | 3x-ui HTTPS 管理面板 |
| 127.0.0.1:8443 | Nginx HTTPS 网站后端（REALITY 回落目标，空闲自动换端口） |

凭据与节点链接保存在仅 root 可读的 `/etc/reality-deploy/result.env`（权限 600）。

## 常用命令

```bash
sudo bash reality.sh                 # 菜单
sudo bash reality.sh install         # 安装
sudo bash reality.sh delete          # 卸载（需输入 DELETE 确认）
sudo bash reality.sh upgrade v3.4.1  # 升级 3x-ui（默认固定版本）
sudo bash reality.sh theme reading   # 更换静态站主题 kitchen|desk|reading
```

## 重跑、备份与回滚

- 重跑 `install` 会检测已部署状态，保留证书、节点凭据和手动修改的网站文件，不会重复安装或升级。
- 备份目录：`/var/backups/reality-deploy`（含站点、面板数据库与配置、升级前备份）。
- 防火墙在首次启用前会保存规则并安排 5 分钟自动回滚；验证新 SSH 会话可登录后自动取消，也可手动取消：

  ```bash
  touch /etc/reality-deploy/ufw-rollback-cancelled
  ```

- 升级前会备份数据库与配置，升级后验证面板登录和原有入站，失败自动回滚到旧版本。

## 固定版本与验收状态

- 3x-ui 默认固定到 `v3.4.1`，可通过环境变量 `XUI_RELEASE` 覆盖；仅在完成验收后修改默认值。
- 本项目尚未在真实 VPS 上完成最终验收。上线前请在干净 Debian 12 VPS 验证：首次安装、非 22 端口 SSH、重跑、端口冲突退出、升级回滚，以及外网可访问 443 网站与 7777 面板、REALITY 客户端可代理、`certbot renew --dry-run` 通过。

## 排障

- **下载失败**：入口脚本下载失败时不会修改系统；确认 VPS 可访问 `raw.githubusercontent.com`。
- **证书签发失败**：确认 80 端口公网可达，域名 A 记录已指向本机，Cloudflare 已关代理。
- **节点连不上**：确认云安全组放行 443，`ss -tlnp | grep 443` 显示 xray 监听，面板中入站已启用。
- **面板打不开**：确认 7777 放行，用 `sudo x-ui status` 查看服务状态，`sudo x-ui log` 查看日志。
- **SSH 被锁风险**：防火墙启用后若无法新开 SSH 会话，等待 5 分钟自动回滚会自动关闭 UFW 恢复访问。
