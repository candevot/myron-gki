# Universal GKI Builder

一条命令编译 Android GKI 6 个内核族（5.10 / 5.15 / 6.1 / 6.6 / 6.12 / 6.18），内置 root 方案与常用特性补丁，产出可直接刷入的 AnyKernel3 zip。

## 支持矩阵

| 内核族 | 源码分支 | Android | 16k 页 |
|---|---|---|---|
| 5.10-android12 | android12-5.10-lts | 12 | ✗ |
| 5.10-android13 | android13-5.10-lts | 13 | ✗ |
| 5.15-android13 | android13-5.15-lts | 13 | ✗ |
| 5.15-android14 | android14-5.15-lts | 14 | ✗ |
| 6.1-android14 | android14-6.1-lts | 14 | ✓ |
| 6.6-android15 | android15-6.6-lts | 15 | ✓ |
| 6.12-android16 | android16-6.12-lts | 16 | ✓ |
| 6.18-android17 | android17-6.18-lts | 17 | ✓ |

## 用法

1. Fork / 推送到自己的 GitHub 仓库。
2. Actions → **Build Universal GKI** → Run workflow。
3. 选内核族（平时选单族，别点 All）、页大小、root 方案、要开的特性。
4. 跑完在 Artifacts 里取 zip；`release_type` 选 Pre-Release/Release 会自动发 Release。

## 特性开关

`use_susfs` `use_kpm` `use_lz4kd` `use_bbrv3` `use_ntsync` `use_bbg` `use_droidspaces` `use_rekernel` `use_adios` `better_net`

补丁源：`WildKernels/kernel_patches`（BBRv3 / NTSync / 网络杂项 / droidspaces / SUSFS fix）。
root 源：BakaSU、SukiSU-Nova、KernelSU-Next、KernelSU、FinaSU（均走各自 `kernel/setup.sh`）。

## 已知缺口

- `use_rekernel` / `use_adios` 目前只占位不生效：需要外部补丁源，在 `scripts/build.sh` 里设置 `RKPATCH_REPO` / `ADIOS_PATCH` 后接上。
- lz4kd 用 config fragment 打开，若目标分支没有 `CONFIG_ZRAM_DEF_COMP_LZ4KD`，构建会报未知符号，需要先打压缩算法补丁。
- 首次运行必然要按实际报错修 1~2 轮补丁路径（上游仓库结构会变）。

## 风险

刷内核可能导致无法开机。刷之前务必用 `fastboot` 备好本机原厂 boot / init_boot 镜像，能随时回滚。
