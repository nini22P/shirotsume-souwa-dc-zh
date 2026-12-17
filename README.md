# 白诘草话 Dreamcast 版本 简体中文翻译项目

文本移植自 [elementary-particle / my-shirotsume-souwa-patch](https://github.com/elementary-particle/my-shirotsume-souwa-patch)，缺乏校对，未汉化图片。

## 如何打包

1. 双击 `打包工具.bat`（或在终端执行 `powershell -ExecutionPolicy Bypass -File pack.ps1`）。
2. 在弹出的窗口中选择日文原版 `.gdi` 或 `.cue` 镜像以及输出目录，点击“开始打包”即可。

也支持命令行模式：

```powershell
powershell -ExecutionPolicy Bypass -File pack.ps1 -Cli -SrcPath "path\to\disc.gdi" -OutDir "path\to\output"
```

如需设置免安装环境的便携 Python（输出到 `bin\python\`），可运行：

```powershell
powershell -ExecutionPolicy Bypass -File tools\setup_portable_python.ps1
```

## 鸣谢

- [elementary-particle / my-shirotsume-souwa-patch](https://github.com/elementary-particle/my-shirotsume-souwa-patch)
- [amayra / arc_conv](https://github.com/amayra/arc_conv)
