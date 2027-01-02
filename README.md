# Luna Buddy

Luna Ultra 的本地导入助手。适用于 **Apple Silicon、macOS 26 或更新版本**；运行无需 pi、Homebrew、Python、ffmpeg 或其他 CLI。此版本是本机构建，不是已公证的分发版本。

## 使用

1. 用 USB 连接 Luna Ultra，切换为可在 Finder 打开的存储模式。
2. 在 Luna Buddy 选择设备并扫描。在「预览并选片」左侧点素材，右侧可以看照片或手动播放相机原视频；只有勾选框决定本批导入哪些文件。预览不复制文件、不访问 Photos。扫描只比对本地台账里的卷身份、相对路径、文件大小和修改时间；四项一致就跳过，不读取原片内容，也不比对 Photos 的历史导入。已换文件但这四项都相同的情况，扫描不会识别为新增。
3. 确认准备：原样拷贝 JPEG，使用媒体引擎转码受支持的 HEVC MP4（Rec.709 SDR、BT.2020 HLG、Dolby Vision 8.4）。批次列表会显示「原始大小 → 成品大小」。
4. 确认导入 **系统照片图库**。如果被询问，请授予完整的照片访问权限。Photos 写入受管副本，Luna Buddy 核验整批入库后才清理待导入目录。
5. 选择「保留剩余设备文件」，或打开删除清单并明确确认。已入库的原件与同目录下唯一对应的 LRV 代理在同一清单确认；孤立代理、厂商索引和其他素材不动。

准备拔线时，点击侧栏设备名称旁的弹出图标，等 App 提示「设备已安全弹出，可以拔下 USB」。没在运行任务时随时可以弹出，正在播放的预览会先停止。弹出不关闭批次、不删除文件；如果批次还需要访问设备，重新连接同一台 Luna 并刷新设备即可继续。「完成」和「保留剩余设备文件」不会自动弹出。

视频保留原分辨率：1920 × 1080、2688 × 1520 和 3840 × 2160 的视频目标平均码率分别为 8、12 和 20 Mbps。其他分辨率不会自动缩放或转码。

Photos 只收转码视频，不另存相机原视频。转码文件不包含用于 Insta360 Studio 的原有私有后期元数据。暂不支持的格式、时序或无法核验的 HDR 文件不会降级导入，也不会被删除。相机及镜头标签只保留能从素材读取的可信值，不猜测镜头。

如果 App 在入库时退出或中断，打开后可以核对已记录的 Photos 标识；无法核验的文件不会自动重试或被删除。菜单侧栏的「导入记录」可查看逐文件状态。台账与未完成的暂存位于 `~/Library/Application Support/Luna Buddy/`。

## 本地构建和测试

需要 Xcode。可以打开 `LunaBuddy.xcodeproj`，选择 `LunaBuddy` scheme 与 **My Mac**，也可以在项目根目录运行：

```sh
make          # 构建 Release，输出 build/Luna Buddy.app
make test     # 运行自动化测试
make package  # 构建并打包 build/Luna Buddy <版本>.zip
make install  # 安装到 /Applications/Luna Buddy.app；按回车启动
make run      # 构建并打开 App
make clean    # 清理 Makefile 的构建产物
```

也可以用 `make install INSTALL_DIR="$HOME/Applications"` 只为当前用户安装，无需管理员权限。交互安装完成后会询问是否启动；按回车默认启动，输入 `n` 则不启动。非交互执行只安装，不启动 App。

修改 `project.yml` 或增减源文件后，用 `make project` 重新生成 Xcode 工程（仅此命令需要 XcodeGen）。真机验证范围及待验收项目见 [验收记录](docs/validation.md)。
