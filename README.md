# Venera-SSR-fixed

> 基于 [Kiastr/Venera-SSR](https://github.com/Kiastr/Venera-SSR) v2.1.5 的修复分支（GPL-3.0，原仓库版权与免责声明见下）。

## 本分支修复内容

1. **ONNX Runtime 1.23.0 → 1.25.1**：修复骁龙 8 Elite Gen 5（SM8850）+ Android 16 上 MLAS 误用 SME/SVE 指令导致的 SIGILL 闪退（microsoft/onnxruntime#27884）。
2. **新增上色模型支持**：
   - `漫画上色 int8`（manga-colorization-v2 int8，33MB，漫画专用，长边 384，带 retain_ink 墨线还原）
   - `DDColor int8`（ddcolor-paper-tiny int8，57MB，通用/照片）
   - 自选 `.onnx` 模型自动探测推理类型（5 通道 → manga，3 通道 + 2 输出 → ddcolor，3 通道 + 3 输出 → deoldify）
3. **修复 OpenCV 通道 bug**：多通道 Mat 使用单值 `Scalar` 导致 G/B 通道被乘成 0（整页纯蓝），以及 `colorizeManga` 输出 RGB/BGR 顺序错误。
4. **修复切换模型后路径缓存不刷新**：`checkModelAvailable()` 以前只要旧文件存在就返回，导致 `type` 与模型文件不匹配抛异常、静默回退原图（整页无颜色）。
5. **桌面端容错**：`copyUri` 通道在桌面端缺失时回退到 Dart 流式拷贝；桌面端提示 AI 上色/超分仅 Android 可用。

## 构建

```bash
# 需要 Flutter 3.38.5、JDK 17、Android SDK 36、Rust 1.85.1（GNU host 或 MSVC host）
flutter pub get
flutter build apk --release
```

已知依赖：`dynamic_color` 固定在 1.8.1（1.9.0 的 build.gradle.kts 缺少 kotlin-android 插件，与 Kotlin 2.1 不兼容）；AGP 8.9.1。

---

# Venera-SSR

A revision comic reader
support different resource source  
use anime4k to SR.
Black and white cartoon 
via ocr Translate Picture Embedded Text（MML Local inference high quality translation）
All running locally

一个支持不同漫画源，anime4k超分辨率，本地黑白漫画上色，本地ocr翻译的改版漫画阅读器

## Features

**黑白漫画上色**
**Black and white cartoon coloring**
（正在 feature/colorization 分支测试本地 AI 实时黑白漫画上色功能的**更多可选模型**）

**支持webdav同步**

**漫画内嵌文字替换并翻译功能
Cartoon embedded text translation function**

- Read local comics
- Use javascript to create comic sources
- Read comics from network sources
- Manage favorite comics
- Download comics
- View comments, tags, and other information of comics if the source supports
- Login to comment, rate, and other operations if the source supports

## 界面展示 (Screenshots)

### 漫画文字翻译 (Comic Text Translation)

| 翻译前 (Before) | 翻译后 (After) |
|:---:|:---:|
| ![Translation Before](screenshots/translation_before.jpg) | ![Translation After](screenshots/translation_after.jpg) |

### 黑白漫画 AI 上色 (Black & White Cartoon Coloring)

> 使用 int8 轻量模型，阅读时实时本地上色
> Uses int8 lightweight model, Live local coloring while reading

| 上色前 (Before) | 上色后 (After) |
|:---:|:---:|
| ![Colorization Before](screenshots/colorization_before.jpg) | ![Colorization After](screenshots/colorization_after.jpg) |

### 其他界面 (Other Screenshots)

| 漫画源 (Comic Source) | 设置菜单 (Settings) |
|:---:|:---:|
| ![Comic Source](screenshots/comic_source.jpg) | ![Settings](screenshots/settings.jpg) |
| **Anime4K 设置** | **阅读界面 (Reader)** |
| ![Anime4K Settings](screenshots/anime4k_settings.jpg) | ![Reader View](screenshots/reader_view.jpg) |

## Build from source
1. Clone the repository
2. Install flutter, see [flutter.dev](https://flutter.dev/docs/get-started/install)
3. Install rust, see [rustup.rs](https://rustup.rs/)
4. Build for your platform: e.g. `flutter build apk`

## Create a new comic source
See [Comic Source](doc/comic_source.md)

## Thanks

### particularly thanks

Modify and add functions based on
[Venera](https://github.com/venera-app/venera)

### Tags Translation
[![Readme Card](https://github-readme-stats.vercel.app/api/pin/?username=EhTagTranslation&repo=Database)](https://github.com/EhTagTranslation/Database)

## Headless Mode
See [Headless Doc](doc/headless_doc.md)

The Chinese translation of the manga tags is from this project.


#免责声明

不得利用本项目进行任何非法活动。 不得干扰任何公司或个人的正常运营或生活和著作权。 不得传播恶意软件或病毒。 此外，为降低法律风险

🚫禁止在官方平台（如b站）及官方账号区域（如b站微博评论区）销售或**不当**宣传本项目

🚫禁止在微信公众号平台销售或**不当**宣传本项目

🚫禁止利用本项目牟利，本项目无任何盈利行为，第三方盈利与本项目无关

欢迎正常宣传

代码均来自开源项目或AI

