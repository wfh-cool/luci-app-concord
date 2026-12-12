# luci-app-concord

在 OpenWrt 的「服务 → Concord」中管理独立运行的 Concord。支持启动、停止、重启、开机自启、编辑与校验 YAML、下载配置、查看内核日志、清理 Fake-IP 缓存和更新内核。

Concord 的标准输出和错误输出写入 `/tmp/concord-panel/core.log`，不再由 procd 转发到系统日志。每 5 秒检查一次，达到 256 KiB 时保留末尾 32 KiB 到 `core.log.1` 并清空当前文件。路由器重启后日志清空。

## 安装

在本仓库的 Actions 手动运行 Release，从 Releases 下载与固件包管理器对应的 IPK 或 APK。面板不包含内核。安装后刷新 LuCI，必要时重启 rpcd 并重新登录。

在 ARM64 musl 路由器上，把已校验的 OpenWrt 构建压缩包放到 /tmp，然后执行以下命令。升级前先停止服务。

~~~sh
tar -xzf /tmp/concord-openwrt-arm64.tar.gz -C /usr/bin concord
chmod 755 /usr/bin/concord
/usr/bin/concord run --help
~~~

面板支持可信的 HTTPS 内核直链，可使用裸可执行文件、单文件 gzip 或根目录含 concord 的 tar.gz。请先解开 GitHub Actions 的外层 ZIP。面板以 root 运行下载的程序进行启动检查，不验证发布者签名。更新前正在运行的服务会重启。

## 配置

首次使用请在配置页粘贴或上传 YAML，校验后保存并应用。迁移时请先检查监听端口冲突。

~~~sh
/usr/bin/concord -t -c /etc/concord/config.yaml
/usr/bin/concord run -d /etc/concord -c /etc/concord/config.yaml
~~~

第二条命令用于前台调试，运行前先停止面板服务。常规管理使用 /etc/init.d/concord。UCI 的 concord.main.conffile 和 concord.main.workdir 可指定配置与工作目录。Concord 会把外部配置复制到工作目录的 config.yaml。

清理缓存会停止服务，删除工作目录中的 fake-ip.cache、fake-ip6.cache，然后启动服务。不会删除规则集或订阅。面板不提供代理组选择页面。

## 打包

将本目录放到 OpenWrt SDK 的 package/luci-app-concord，安装 LuCI feed 后运行 make package/luci-app-concord/compile V=s。也可以使用仓库自带的 Release 工作流。
