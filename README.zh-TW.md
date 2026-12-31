# CritterCue · 桌邊小動物

切換到哪個桌面，都看得到 Claude Code 的進度

[English](README.md) · [安裝](#安裝) · [隱私權](#隱私權) · [資安回報](SECURITY.md) · [版本紀錄](CHANGELOG.md)

搭配 Claude Code 使用的 macOS 原生 App，小巧不佔空間。像素寵物會浮在所有桌面和全螢幕 App 上方，讓你隨時知道 Claude Code 正在工作、已經完成，還是在等你回覆。

![12 隻寵物](docs/pets.png)

> [!NOTE]
> 這是個人製作的非官方專案，與 Anthropic 無關，也未經其認可。

## 寵物會告訴你什麼

![寵物的六種狀態](docs/states.zh-TW.png)

泡泡會顯示目前在做什麼、資料夾名稱和經過時間。同時開著多個工作階段時，最多列出四個，其餘顯示數量；寵物則會表現最需要你注意的那一個。

| 操作 | 功能 |
| --- | --- |
| 拖曳 | 移動寵物 |
| 點一下 | 打開 Claude 桌面版 |
| 按右鍵 | 打開選單 |

右鍵選單可以：

- **選擇寵物**：經典小貓、貓、狗、棕熊、熊貓、小雞、水獺、貓頭鷹、海豹、花豹、鹿、浣熊
- **寵物大小**：小、中、大、特大
- 開關進度泡泡、自動走動、登入時自動啟動，以及和 Claude Code 的連接
- **語言 / Language**：繁體中文或 English。還沒選擇前，中文系統會顯示繁體中文，其他語言顯示英文。

## 每種動物的走路方式都不同

![每種動物的走路方式](docs/walking.gif)

狗會小跑，花豹壓低身體潛行，海豹用肚子拱著前進，貓頭鷹則是用飛的。需要你回覆時、剛完成的 20 秒內、滑鼠移到牠身上時，以及系統開啟「減少動態效果」時，寵物會停在原地。

## 安裝

**這裡不提供建置好的 App，請在自己的 Mac 上從原始碼建置。** GitHub 的「Download ZIP」只包含原始碼。

需要 macOS 13 以上、最新版的 Claude Code（終端機或 Claude 桌面版的 Code 分頁），以及 Apple 的 Command Line Tools（命令列工具），不需要安裝完整的 Xcode。還沒安裝工具的話，請打開「應用程式 → 工具程式 → 終端機」執行下列指令，並等安裝完成：

```sh
xcode-select --install
```

建置出來的 App 同時支援 Apple Silicon 與 Intel Mac，但尚未在 Intel Mac 或 macOS 13 實際執行過。

### 1. 取得原始碼

使用 Git：

```sh
git clone https://github.com/andiran/CritterCue.git
cd CritterCue
```

或在本頁按「Code → Download ZIP」，解壓縮後執行：

```sh
cd ~/Downloads/CritterCue-main
```

### 2. 建置並安裝

```sh
sh build.sh --install
```

CritterCue 會安裝到你個人資料夾裡的「應用程式」（`~/Applications`）並自動打開。如果 `/Applications` 裡已經有 CritterCue，會直接取代那一份。

### 3. 連接 Claude Code

第一次啟動時，寵物會問要不要連接。按「連接」，再重新開始一個 Claude Code 工作階段。

## 更新

新的寵物和修正都會放在原始碼裡。在專案資料夾執行：

```sh
git pull
sh build.sh --install
```

如果是用「Download ZIP」下載的，請重新下載原始碼，再做一次步驟 2。原本的寵物、大小和 Claude Code 連接都會保留。

App 不會連網，所以不會主動通知更新。新增了什麼，請看[版本紀錄](CHANGELOG.md)。

## 隱私權

- **儲存的資料**：每個工作階段的狀態、工具名稱、資料夾名稱、時間、程序編號和工作階段編號，存在 `~/Library/Application Support/CritterCue`。不會儲存對話、指令或檔案內容。
- **設定檔**：經你同意後，App 會在 `~/.claude/settings.json` 加入 [hooks](https://code.claude.com/docs/en/hooks)，並先在旁邊備份成 `settings.json.crittercue-backup`。其他設定的內容不變，但檔案會重新排版，欄位也會重新排序。
- **網路**：不連網，沒有分析、帳號或上傳功能。

## 移除

1. 在寵物身上按右鍵，取消「連接 Claude Code」；如果開了「登入時自動啟動」，也一起關掉。請先做這一步，hooks 才會移除。
2. 選「結束寵物」。
3. 把「應用程式」裡的 CritterCue 丟進垃圾桶。想一併刪除資料，請刪除 `~/Library/Application Support/CritterCue`。

## 開發

`pet.swift` 是 App 本體，包含所有圖案。`hook.swift` 是 Claude Code hooks 執行的小程式。

```sh
sh build.sh
sh Tests/run.sh
```

測試只使用暫存資料夾，不會動到你的設定。建置出來的 App 採用本機臨時簽章，未經 Developer ID 簽署或 Apple 公證。

## 授權

[MIT](LICENSE) © 2026 Andiran。Claude 是 Anthropic 的商標。
