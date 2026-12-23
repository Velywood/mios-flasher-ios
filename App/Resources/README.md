# 内置资源目录

本仓库**不包含**九号官方的固件包和主题包。需要 App 内置固件或主题时，请自行从官方 APK / Release 提取后放到本目录，并在本地构建：

- `mios-tft.bin`
- `Stock_TFT_2.5.15_FullAB_Rollback.bin`
- `eva_system01.ntm`（v1.6.5 可选）
- `bmw_id8.ntm`（v1.6.5 可选，BMW iDrive 8 主题）
- `ktm_track_big.ntm`（v1.6.5 可选，KTM 赛道主题）

这些文件已在 `.gitignore` 中忽略，不会被 `git add` 提交。也可以在 App 中直接「导入本地固件 / 本地主题」。