# Spectrum 媒體 Session

用 `./build-cli.sh` 產生 `build/spectrum-cli`。CLI 不需開啟視窗或載入 Gyroflow。

## 一次執行

在專案根目錄執行以下指令。這個範例的輸出路徑須為新檔。

```sh
mkdir -p build/edits
build/spectrum-cli run --automation-read-root SpectrumUITests/E2EFixtures \
  --automation-write-root build/edits --open richexif.jpg \
  --command '{"id":"image.rotateLeft"}' \
  --command '{"id":"image.crop","params":{"x":0,"y":0,"width":0.5,"height":1}}' \
  --save richexif.jpg.xmp
```

## 多次呼叫

`serve` 每行接受一個 JSON 物件，以下範例在同一個行程內操作。

```sh
build/spectrum-cli serve --automation-read-root SpectrumUITests/E2EFixtures <<'REQUESTS'
{"tool":"doc_open","arguments":{"path":"richexif.jpg"}}
{"tool":"command_list","arguments":{"compact":true}}
{"tool":"command_batch","arguments":{"commands":[{"id":"image.flipH"},{"id":"image.rotateRight"}]}}
{"tool":"command_run","arguments":{"id":"edit.undo"}}
{"tool":"doc_inspect"}
REQUESTS
```

MCP 用戶端以 stdio 啟動 `build/spectrum-cli mcp --headless --automation-read-root /absolute/input --automation-write-root /absolute/output`。請換成實際存在的路徑。每個 Headless 行程持有獨立 Session，結束時捨棄未儲存的編輯。

- 至少指定一個讀取或寫入目錄。讀取目錄可重複，寫入目錄只能有一個。拒絕目錄內的符號連結和任何 `..` 路徑片段。
- `doc_open` 載入圖片或影片及同名附加 `.xmp` 的編輯。用 `list_documents` 查詢 ID。Headless 支援 `doc_select` 切換文件和 `doc_close` 關閉文件。未儲存時須先存檔或傳入 `force: true`。
- `command_run` 可傳 `doc` 指定其他文件。支援 `image.rotateLeft`、`image.rotateRight`、`image.flipH`、`image.crop`、`image.restore`、`edit.undo` 和 `edit.redo`。裁切座標為旋轉後圖片左上角起算的 0 到 1 比例。
- `command_batch` 最多 256 步，出錯時保留先前已完成的步驟。每行輸入上限 1 MiB。批次結果累計超過 1 MiB 時，已執行的那一步會計入 `completed`，但不會列出它的完整結果。重試前請先查詢文件。
- `view.zoom` 接受照片縮放倍數 `factor`（大於 0、最多 1024，1 表示適合視窗）。`view.edr` 接受布林值 `enabled`。這兩項偏好只保留在各文件的 Session，不影響復原、預覽或匯出。實際 EDR 效果取決於媒體和螢幕。
- `media_metadata` 讀取原檔資訊。照片提供 EXIF、HDR 類型與檔案大小，有定位資訊時會包含經緯度。影片提供尺寸、編碼、時長、幀率與檔案大小。
- `render_preview` 回傳 PNG，`max_side` 預設 1024，最大 2048。預覽使用 ImageIO 縮圖，無法用來驗證螢幕 HDR 效果。
- `doc_save` 寫入 XMP，保持原始媒體不變。讀寫共用同一個根目錄授權時，可以省略 `path`，CLI 也能只寫 `--save`。不同目錄、別名和巢狀授權請先指定新的 `.xmp` 路徑。另存後，`doc_inspect` 的 `savePath` 會更新。外部程式更動過的檔案會拒絕覆蓋。寫入目錄沒有隱含讀取權限。
- `image.duplicate` 建立未存檔的照片複本，沿用原始像素，編輯歷史和存檔目標獨立。未指定 `doc` 時會選取新複本。`edit.copy` 和 `edit.paste` 在照片間複製整組編輯，只使用 Session 內的剪貼簿。
- `app://document` 與 `app://commands` 即時反映文件與命令。用 `agent_folders` 查詢授權目錄。

## 媒體目錄與影片

以下範例在讀取根目錄列出 MP4，開啟選取的影片，定位到第 3 秒，再調整目前影片的 Gyro 設定。沒有呼叫存檔，所以結束時捨棄編輯。

```sh
build/spectrum-cli serve --automation-read-root SpectrumUITests/E2EFixtures <<'REQUESTS'
{"tool":"library_list","arguments":{"folder":".","query":"mp4","limit":20}}
{"tool":"library_select","arguments":{"paths":["video_01.mp4"]}}
{"tool":"library_open"}
{"tool":"command_run","arguments":{"id":"video.seek","params":{"seconds":3}}}
{"tool":"command_run","arguments":{"id":"gyro.set","params":{"smooth":0.4,"horizon_lock_enabled":true}}}
{"tool":"doc_inspect"}
REQUESTS
```

- `library_list` 只列出指定目錄的直接子項目，會配對 Live Photo。支援 `query`、`offset` 和 `limit`，每頁最多 500 項。Live 模式的 `library_select` 只能改變目前網格目錄的選取。`library_open` 開啟最後選取的媒體。
- `video.play`、`video.pause`、`video.seek` 不改變編輯歷史。Headless 以時間軸計時，沒有音訊或視窗。Live 模式下目前詳情頁的播放命令會送到 AVPlayer。預覽與圖片匯出使用啟動工作時的時間點。
- `gyro.set` 合併部分參數，`gyro.reset` 移除自訂設定。兩者支援復原、重做和 XMP 往返。可向 `command_list` 查詢 `gyro.set` 的參數，禁止透過命令改變鏡頭資料庫路徑。無視窗預覽使用 AVFoundation 原始畫格，不套用 Gyroflow 防震。

## 共用無視窗 Session

多個客戶端可透過同一個 `serve --tcp` 行程操作相同文件。使用下列指令啟動伺服器。範例只授權讀取，連接埠 0 表示由系統分配。

```sh
build/spectrum-cli serve --tcp 0 --automation-read-root "$PWD/SpectrumUITests/E2EFixtures"
```

在另一個終端機或 MCP 用戶端啟動轉接行程。兩邊的授權目錄與順序必須一致。

```sh
build/spectrum-cli mcp --server --automation-read-root "$PWD/SpectrumUITests/E2EFixtures"
```

伺服器只監聽 IPv4 loopback。握手完成後才接受 JSON Lines。連線資訊與憑證存放在 `~/Library/Application Support/Spectrum/Automation/Headless`，與桌面視窗分開。同時只能有一個行程持有該目錄。關閉用戶端不會關閉 Session，伺服器收到 Ctrl+C 或 SIGTERM 才清理連線資訊並離開。`--server` 不會切換到其他 Session。

## Spectrum 啟動與 MCP 連線

| Spectrum 啟動參數 | GUI | MCP |
| --- | --- | --- |
| Finder 雙擊、Dock 或 `open -a Spectrum` | 顯示 | 控制桌面視窗 |
| 直接執行 binary 或 `./run.sh` | 不開視窗，不載入 SwiftData 圖庫 | 背景 Session |
| `--headless` | 不開視窗 | 背景 Session |
| `--disable-headless` | 顯示 | 控制桌面視窗 |
| Finder 或 `open` 啟動時指定 `--disable-mcp` | 顯示 | 關閉 |
| 直接執行 binary 時指定 `--disable-mcp` | 不開視窗 | 不啟動服務，程式直接結束 |
| `--disable-headless --disable-mcp` | 顯示 | 啟動時關閉 |

視窗模式與 MCP 開關各自生效且不寫入偏好設定。若同時傳入 `--headless` 與 `--disable-headless`，以最後一個為準。舊的 `--enable-mcp` 已不需要。GUI 模式可在 Settings → Automation 切換當次連線。啟動旗標只對新行程生效。

```sh
./build.sh
app=build/DerivedData/Build/Products/Debug/Spectrum.app/Contents/MacOS/Spectrum
"$app"                         # 背景 MCP，Ctrl+C 結束
# 或改用下列方式開啟視窗
"$app" --disable-headless
```

開發腳本 `./run.sh` 也會轉交兩個旗標，執行前會先結束同名的 Spectrum 行程。`./build.sh -o` 會明確要求開啟 GUI。背景和 GUI 共用同一個 App 連線位置，同時只能由一個行程持有。背景執行時 `ui_inspect.window` 為 false，不能使用原生視窗動作。`spectrum-cli mcp --headless` 則建立獨立 Session，不會連到已啟動的 App。`--server` 用於獨立的 `serve --tcp` 服務。

MCP 僅監聽 IPv4 loopback，預設由系統分配連接埠。首次啟用會建立 `~/Documents/ArtCraft/Agents/Spectrum`，只將此目錄授權給用戶端讀寫。macOS 若要求存取「文件」，需要先允許才能使用預設目錄。

開啟 App 後，以下命令會啟動 stdio 用戶端。若已自訂資料夾，請改用設定頁顯示的完整路徑，並省略未授權方向的旗標。

```sh
folder="$HOME/Documents/ArtCraft/Agents/Spectrum"
build/spectrum-cli mcp --automation-read-root "$folder" --automation-write-root "$folder"
```

在設定頁關閉開關或關閉受控視窗會撤銷目前連線。連線啟用期間，切換到其他視窗不會轉移控制權。

設定會記住連接埠及手動選擇的讀寫目錄。可用 Remove 分別取消讀取或寫入。移除兩者、已選目錄無法開啟或連接埠被佔用時，設定頁會顯示原因，修正後可按 Retry。MCP 工具無法修改這些設定。一般的 `--userdir` 測試啟動會隔離連線目錄，且不讀取日常桌面授權。

MCP 每次呼叫重新讀取 `~/Library/Application Support/Spectrum/Automation/agent-connection.json`。同目錄的 `agent-control.token` 權限為 0600，雙方用 32 位元組 nonce 及 HMAC-SHA256 驗證。請勿分享 token。變更授權目錄後，舊參數會被拒絕。若收到 outcome unknown，請先檢查文件與輸出，避免重複操作。

`--when-closed` 預設為 `error`。`launch` 嘗試開啟 CLI 旁或 Debug 建置目錄內的 Spectrum.app，透過 `open --args --headless` 明確要求背景 MCP，不會替執行中的視窗切換開關。`headless` 會固定使用該 MCP 行程的獨立 Session，直到重新啟動行程。Live 編輯在記憶體內進行，指定 `doc` 可操作背景文件，畫面不隨之切換。要寫入磁碟請明確呼叫 `doc_save` 或 `doc_export`。

## 工作與匯出

`doc_export` 的 `path` 必須是新的 PNG 或 JPEG 路徑（.png、.jpg、.jpeg）。單次執行可用 `--export result.png`。匯出依原始解析度套用目前編輯，不改變文件儲存狀態。HLG 照片匯出 JPEG 時與桌面共用 SDR 色調轉換。

MCP 會在背景進行預覽和匯出。`serve` 請在請求最外層加上 `id` 以啟用非同步回覆。沒有 ID 的舊式請求會依序執行。

```json
{"id":1,"tool":"doc_export","arguments":{"path":"result.png"}}
{"id":2,"tool":"jobs_list","arguments":{}}
```

可用 `job_cancel` 傳入工作 ID，或傳送 MCP `notifications/cancelled` 指定請求 ID。Headless、Live 和共用伺服器都支援 `_meta.progressToken`，沒有 token 時不送通知。取消在解碼、轉換、編碼等階段之間檢查。匯出先寫暫存檔，Session 確認工作仍有效才發布，既有檔案不會被覆蓋。

### 批次與取消

`command_run` 和 `command_batch` 支援 `file.export`、`file.save` 與 `file.close`。路徑或強制關閉旗標放在 `params`。以下範例在複本套用旋轉，匯出後復原。使用已開啟照片且授權寫入目錄的 Session 執行。

```json
{"tool":"command_batch","arguments":{"commands":[{"id":"image.duplicate"},{"id":"image.rotateLeft"},{"id":"file.export","params":{"path":"left.png"}},{"id":"edit.undo"}]}}
```

匯出開始後，視窗持有工作快照，客戶端只輪詢原來的工作。取消後，後續命令不會執行，已完成的編輯仍在歷史中。Live 連線中斷後，未領取的暫存結果最多保留 5 分鐘。

控制通道回報 `timeout: not run` 代表已撤回排隊中的請求。若收到 `timeout: no reply in 60s`，操作已開始，須先查詢文件再決定是否重試。客戶端不會自動重送寫入命令。

## 驗證

執行 `./CLI/Tests/live.sh` 以隔離的連線目錄測試多個 MCP 子行程、視窗 Session、權限不符、重連和 Headless fallback。此測試不會替你開啟桌面控制。

執行 `./test.sh` 測試引擎，執行 `./build-cli.sh && python3 CLI/smoke.py` 測試三種命令列入口。

## 桌面視窗與 Session

每個視窗持有一個 `WindowSession`。側欄、搜尋、網格選取、導覽順序、詳情頁和資訊面板讀取同一個 `SpectrumSession`。資料夾掃描提供原始中繼資料和初始 XMP。開啟文件後，縮圖、底片列和詳情頁一律套用文件當下的編輯，重新掃描不會取代歷史。回到網格保留已開啟的文件。

`ui_inspect` 回傳 `window`、`visible`、`selection` 和 `inspector`。其中 `visible` 是視窗正在顯示且有權讀取的文件 ID，沒有對應文件時為 null。`doc_inspect` 預設查詢目前作用中的文件。Live 指定 `doc` 編輯背景文件時，畫面仍顯示原本的文件。桌面按鈕永遠以畫面上的文件 ID 為目標。

桌面直接進行的編輯會排入 XMP 自動儲存。每次寫入只確認當次快照，若使用者操作後又有 Live 編輯，後者仍是未儲存狀態。同一目標寫入中會拒絕重疊的 `doc_save`，請在完成後確認文件狀態。桌面寫入失敗時會顯示錯誤。Live 的讀寫權限與桌面書籤分開。各視窗擁有自己的匯入佇列與檔案剪貼簿，macOS 系統剪貼簿仍可跨應用程式使用。

| 命令 | 參數與作用 |
| --- | --- |
| `view.inspector`、`view.gyroPanel` | 布林值 `enabled` 控制資訊面板及影片的 Gyro 分頁。 |
| `crop.begin`、`crop.update` | 開始裁切後用 `x`、`y`、`width`、`height` 更新 `cropDraft`。 |
| `crop.commit`、`crop.cancel` | 套用一次或捨棄草稿。變更圖片編輯或離開詳情時會清除裁切草稿。 |
| `livePhoto.play`、`livePhoto.stop` | 播放或停止配對的 MOV。播放期間 `render_preview` 讀取授權的影片畫格，匯出仍使用編輯後的靜態照片。 |
| `video.volume`、`video.mute` | `level` 範圍為 0 到 1，`enabled` 為布林值。調高音量解除靜音。 |
| `gyro.enable` | `enabled` 設定防震偏好。`stabilizationRequested` 表示要求啟用，實際效果仍取決於影片及 GyroCore。 |
| `gyro.draft`、`gyro.apply`、`gyro.cancel` | 草稿使用與 `gyro.set` 相同的欄位。切換影片保留各自草稿，套用時才建立復原紀錄。 |

顯示和播放設定不寫入 XMP。SwiftUI 負責顯示、手勢、動畫與系統對話框。AVPlayer 回報播放位置，視窗持有解碼器與畫面快取。遠端命令無法取得桌面書籤、擴大資料夾權限或代替使用者確認刪除。

## 桌面、CLI 與 MCP 操作對照

CLI 的 `--tool` 接受工具名稱與參數，MCP 用 `tools/call` 傳入同名工具。使用 Live 前，請確認設定頁顯示監聽位址，並讓用戶端的讀寫根目錄及順序與桌面授權一致。以下範例假設只有一個讀取根目錄，且該資料夾已加入側邊欄。

```sh
build/spectrum-cli run --live --automation-read-root /absolute/input \
  --tool '{"tool":"library_show","arguments":{"path":"photo.jpg"}}' \
  --command '{"id":"view.actualSize"}' \
  --tool '{"tool":"ui_inspect"}'
```

| 功能 | 工具或命令 | 行為 |
| --- | --- | --- |
| 瀏覽及搜尋 | `library_browse`、`library_list`、`library_search` | `folder` 指定目錄。遞迴搜尋的 `query` 至少兩字，預設 200 筆，最多 500 筆，每個根目錄最多掃描 128 個目錄。檢查 `truncated`。 |
| 網格選取 | `library_select` | 傳入 `paths` 和 `mode`，支援 replace、toggle、extend。 |
| 鍵盤導覽 | `library_navigate` | `action` 可用 previous、next、up、down、pageUp、pageDown、all、clear、open、parent。 |
| 詳情與網格切換 | `library_show`、`library_back` | 顯示指定 `path` 或目前選取。單純開啟文件不切換桌面畫面。 |
| 縮放 | `view.fit`、`view.actualSize`、`view.zoomIn`、`view.zoomOut` | 用命令操作目前文件。 |
| 視窗狀態 | `ui_inspect`、`ui_set` | 可調整 theme（system、light、dark）、diagnostics、inspector、imports 和 bufferSeconds（0、1、2、5、10）。設定只套用到該 Session。 |
| 資料夾 | `library_mkdir`、`library_rename` | 建立用 `path`，更名另傳 `name`。更名要求同一根目錄有讀寫權限，且目錄未使用中。 |
| 複製原檔 | `doc_copy` | `path` 指定同副檔名的新檔。不覆寫，不包含 XMP。 |
| 匯入清單 | `import_scan` | 掃描授權的 `folder`，可設定 `limit`。日期採修改時間，配對 MOV 不重複列出。Live 會更新匯入面板。掃描不會搬移檔案。 |
| 桌面功能 | `desktop_action` | 僅限 Live。支援 fullscreen、exitFullscreen、expandImports、collapseImports、closeImports、reveal、share、copy、cut、paste、trash。 |

`awaitingUser: true` 代表已提出請求。分享仍須選擇服務，網格檔案操作仍須在桌面確認。剪下、移到垃圾桶要求來源有讀寫授權，貼上要求目的地可寫。新增授權、裝置自動偵測、拖放匯入群組與系統對話框仍由使用者操作。

## MCP 操作測試

| 指令 | 驗證範圍 |
| --- | --- |
| `./test.sh` | 先執行 MCP 情境，再以命令列啟動獨立的 Spectrum 測試 App，傳入 `--userdir` 並測試預設背景模式與 `--disable-mcp`。透過 CLI 的 `mcp` 模式確認連線、旋轉、復原和預覽。結束該測試行程後只執行不建立視窗的原生 XCTest。預設不執行 GUI 測試，也不需 UI 自動化授權。 |
| `./test.sh --mcp` | 使用相同的 MCP 情境測試 Headless 與隔離的 Live WindowSession。這兩種測試不開啟桌面 App。另測試多個用戶端、TCP、取消、斷線和重新連線。 |
| `./test.sh --coverage` | 跑預設無視窗測試，僅對 MCP 測試用的 CLI 和 WindowSession 宿主量測 LLVM coverage。加上 `--mcp` 可略過原生測試。不可搭配 `--gui` 或 `-t`。 |
| `./test.sh --gui` | 執行原生視窗、SwiftUI 渲染、焦點、播放畫面與 SpectrumUITests。 |
| `./test.sh --mcp --gui` | 跑完 MCP 情境後，再用隔離的 Spectrum App 視窗驗證畫面與 MCP 雙向同步。需要 macOS UI 自動化授權。 |
| `./CLI/Tests/window.sh` | 只執行獨立 App 視窗測試。 |
| `./CLI/Tests/live.sh` | 同時保留 CLI run --live 與 MCP 的互通檢查。 |

`CLI/Tests/mcp_session.py` 透過 stdio 連上 MCP，執行初始化、工具探索和工具呼叫。測試會比對 `command_list` 和 `tools/list`，新增命令或工具時需要補上案例。輸出中的 `rejection only` 表示該模式只確認了拒絕行為，例如 Live 拒絕 `doc_select`。`job_cancel` 會使用 `jobs_list` 取得進行中的匯出工作 ID，確認取消後沒有殘留檔案或工作。`live.py` 另驗證 MCP 取消通知。Live 測試宿主沒有原生視窗，`desktop_action` 的成功操作由獨立 App 測試驗證。

測試會檢查協定版本回覆、工具參數 schema、資源內容與錯誤碼，並用文件清單及作用中文件驗證切換和關閉。兩份文件交錯編輯和復原後，另開 MCP 行程讀回 XMP 並比對預覽，再測試重存、外部變更與另存。匯出案例透過 macOS 的 `sips` 解碼 BMP，取樣確認翻轉後的紅藍位置。讀寫權限分開測試，Headless 另驗證多個讀取目錄與符號連結限制。

`build/coverage/mcp/` 包含 `report.txt`、`summary.json` 和 `html/index.html`。報告涵蓋 CLI 與 Session 的 11 個 Swift 檔案，不合併原生 XCTest，也不代表整個 App 的覆蓋率。正常結束或測試失敗時會移除該次測試的執行檔、媒體、連線資訊和 LLVM 原始資料。保留報告、`build/test.log`、Xcode 建置產物與編譯快取。

批次測試在同一份文件依序裁切、匯出 JPEG 和複製原檔，確認進度通知、成品尺寸與原始位元組。遇到檔名衝突或未知命令時，檢查已完成的編輯仍可復原、後續命令未執行、既有檔案未被覆寫。啟動失敗測試會把 CLI 複製到沒有 Spectrum.app 的暫存目錄，確認找不到 App 時回傳錯誤，不會開啟桌面視窗。

案例包含多選、翻頁、搜尋、匯入、預覽像素尺寸、復原後 PNG 逐位元組比對、裁切草稿、Live Photo、影片與 Gyro、文件複製、XMP、匯出和路徑限制。測試資料和連線資訊皆放在暫存目錄，不使用日常桌面視窗的授權。

## 原生元件與輸入事件測試

在專案根目錄執行下列命令。首次建置 GyroCore 需要支援 Rust 2024 的 Cargo，Xcode 找不到 Cargo 時仍可使用預先建好的本專案產物。

```sh
cargo build --manifest-path gyro-wrapper/Cargo.toml --release --locked
./test.sh
./test.sh --gui
```

`./test.sh --gui` 會先透過 `CLI/Tests/gui.sh` 測試原生視窗。測試用戶端只從暫存目錄取得連線資訊，避免連到使用者正在工作的視窗。測試宿主使用 NSWindow、PhotoDetailView 與原生播放器，檢查播放圖層、裁切狀態、影片時間和暫停狀態。背景測試中的 GyroCore 測試從建置好的 App 載入動態函式庫，預設在測試影片加入合成 CAMM 軌道，亦可用 `SPECTRUM_GYRO_VIDEO` 指定內含陀螺儀資料的影片。

`./test.sh --gui` 接著以本機簽署執行完整 XCUITest。使用 `./test.sh --gui -t AppLaunchTests` 可單獨執行指定的 XCUITest。舊的 `-u` 和 `--ui` 請改用 `--gui`。macOS 要求驗證時，須在解鎖的桌面上核准「Enable UI Automation」。可用 `/usr/bin/automationmodetool` 查詢狀態。測試腳本不會修改系統驗證政策。

### 獨立 App 視窗的雙向驗證

執行 `./CLI/Tests/window.sh` 可單獨跑 `LiveWindowUITests`。這組測試使用獨立建置目錄，只有此測試版本帶有 `SPECTRUM_UI_LIVE`。測試建立暫存照片與影片副本，預填唯讀根目錄及獨立的連線目錄，每次都以 `--disable-headless` 開啟視窗。XCUITest 第二次啟動另加 `--disable-mcp`，確認未啟用，測試手動開關後再移除該旗標重啟驗證連線。一般版不會預填這些路徑。

測試從 MCP 開啟照片、旋轉、復原及進出裁切，檢查預覽及畫面控制項。由 GUI 切換資訊面板後，MCP 讀回狀態、切換影片、回到網格並掃描與關閉匯入面板。這項測試使用另一個建置配置，請與 `./test.sh --gui` 依序執行，避免兩組測試同時控制桌面。
