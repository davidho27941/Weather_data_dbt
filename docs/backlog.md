# 任務清單（Backlog）

建立日期：2026-10-20。盤點來源：`feat/cwa-cumulative-semantics-fix` 分支的未提交改動、
GCP 正式環境狀態（Cloud Scheduler / Cloud Run Jobs / bronze 表）、2026-10-15 爬蟲修復
（weather-crawler PR #18）的後續，以及 `docs/portfolio_gap_analysis.md` 的優先建議。

狀態標記：`[ ]` 未開始、`[~]` 進行中、`[x]` 完成。完成後請更新本檔並寫上日期。

---

## P0 — 資料正在流失或有安全疑慮，本週內處理

### 1. 保住 dbt 分支上未提交的工作 — **完成**（2026-12-06）
- [x] 2026-10-20：模型/ADR/README 與 runbook、cost_performance、wif_migration（en/zh）、backlog 已分三個 commit 推上 origin（`6e079cd`、`1122786`、`2d6c8e8`）。原規劃 commit 清單：
      （`stg_observations.sql`、`stg_rain_fall_stations.sql`、`_models.yml`、ADR-004、README、
      `docs/runbook.md`、`docs/cost_performance.md`、`docs/wif_migration*.md`、`docs/portfolio_gap_analysis.md`、
      `weather_data_dbt/setup_sa.sh`）
- [x] `portfolio_gap_analysis.md` 決定不入庫（2026-10-20）；已加入本機 `.git/info/exclude`，檔案保留在工作目錄
- [x] `weather_data_dbt/setup_sa.sh` 決定不入庫（2026-10-20）；已加入本機 `.git/info/exclude`
- [x] 2026-12-06：已 `git stash drop`。該 stash（2026-05-09 建於 `feat/refactor-sql`）只在 `.gitignore` 加了 `docs/` 一行，`docs/` 現已入庫，內容過時
- 完成條件：`git status` 乾淨，分支已推上 origin。

### 2. 更換 CWA API token — **完成**（2026-10-20）
- 2026-10-20 進度：使用者已新增 secret 第 2 版並停用第 1 版（04:28 UTC）。因 Cloud Run 仍指向已停用的第 1 版，
  立即以 `gcloud run services update --update-secrets CWA_AUTH_TOKEN=codis-api-token:2` 切換（revision 00015）。
  weather-crawler PR #20 把 CI 部署指令的 `:1` 改為 `:2`；該分支 push 時因 main 的 deploy 閘門尚未恢復（PR #19 未合併）
  而被 CI 直接部署為 revision 00016（同樣使用第 2 版，無害，但再次印證任務 3 的必要）。04:43 UTC tick 已在 00016 上以新 token 成功抓取。
- 原因：舊 token 以明文出現在 Cloud Logging 的 `Starting to fetch data from …?Authorization=…` 行，
  2026-06-01 至 2026-10-15 每 10 分鐘一筆；30 天保留期內仍可查到。
- [x] 到 CWA 開放資料平台重新產生 API 授權碼（2026-10-20，使用者）
- [x] `gcloud secrets versions add codis-api-token`（第 2 版，2026-10-20，使用者）
- [x] 把 weather-crawler CI 的 `--set-secrets` 改成 `:2`：PR #20 已於 2026-10-20 06:16 UTC 合併，CI 部署 revision 00018 成功（Ready、第 2 版 secret）。
- [x] 舊授權碼已失效：CWA 平台重新產生授權碼時即同步作廢舊碼，無需另行操作（2026-10-20，使用者確認）
- 完成條件：Cloud Run 使用新版本 secret，舊 token 已失效，GCS 持續每天 144 個檔案。
- 狀態：**完成**（2026-10-20）。附註：PR #19 先合併時觸發的部署因 main 仍指向第 1 版而失敗（revision 00017 未接流量，服務未中斷），PR #20 合併後恢復。

### 3. 收緊 weather-crawler 的 CI 部署條件 — **完成**（2026-10-20）
- 原因：2026-05-26 把 deploy job 的 `if: github.event.pull_request.merged == true` 註解掉後，
  任何分支 push 都會直接部署到正式環境（10-15 的修復即因此在合併前就上線）。
- [x] 2026-10-20：weather-crawler PR #19 已合併，deploy 條件為 `workflow_dispatch || pull_request.merged`；分支 CI 驗證 deploy 顯示 skipped。
- 完成條件：feature branch push 只跑 pytest，不跑 deploy。

---

## P1 — 讓正式 pipeline 重新運轉

### 4. 驗證並合併 dbt 分支（即 README 中預留的 PR #11）
- 背景：分支修正 CWA `Precipitation` / `SunShine` 為日累積值的語意、加入台北 00:00 強制歸零、
  LAG 改為不用 `IGNORE NULLS`、新增 15 分鐘間隔守衛。未提交的 SQL 改動尚未經任何 dbt 驗證。
- [x] 本機 dbt 環境：repo 根目錄的 `.venv` 已有 dbt-core 1.11.9 / dbt-bigquery 1.11.1（2026-10-20 盤點時漏看，2026-12-05 更正）
- [x] 2026-12-05：`dbt build --target dev --full-refresh` 全量 bronze 通過（PASS=73 WARN=5 ERROR=0）。改用 `dev` target（輸出 `weather_dev_*`），不動正式 stg 資料集。
      首次執行有 1 個失敗，因而追加：日照 `-10` sentinel → NULL、違反單調後下一筆也 NULL、CI 取樣改以 bronze `max(measure_at)` 為基準（原本以現在時間為基準，bronze 過期時取到 0 筆）。細節見 `docs/pr_desc.md`。
- [x] 2026-12-05：站 `467571` 04-26 → 04-27 台北邊界抽查符合 ADR-004（00:00 原始 13.0、清理後 0、window NULL）
- [x] 2026-12-05：PR #11 合併（merge commit `a3f9e84`），dbt CD / bronze CD 成功，三個 Job 換到 image `a3f9e846aa0a`
- [x] 2026-12-05：`stg` 以 Cloud Run Job 執行 `build --full-refresh` 成功（execution `dbt-weekly-build-sqmm7`，PASS=73 WARN=5 ERROR=0，marts 2,801 萬筆）
- [ ] `weather_dev_*` 三個資料集是驗證用的，確認不需要後可刪（2026-12-06 驗證 PR #32 時以完整歷史重建過一次）
- 完成條件：PR 合併進 main，GitHub Pages 的 dbt docs 反映新欄位描述。

### 5. 恢復三個 PAUSED 的 Cloud Scheduler 排程
- **2026-12-05 更正成因**：稽核紀錄顯示 2026-05-26 13:50 UTC 全部 `weather_*` dataset 被刪除後重建（`weather_raw` 14:01、stg 三個 14:19）。
  dataset 層級授權隨刪除消失，`dbt-runner` / `bronze-loader` / `gha-ci` 自那時起無權限，Terraform state 卻仍記著授權；
  bronze 停在 13:50 就是刪除的時刻。先前記的「因 `accepted_range` 失敗而暫停」只是其中一部分。2026-12-05 以 `terraform apply` 補回 9 筆授權。
- [x] 2026-12-05：bronze 回補 2026-05-09 → 06-01 與 2026-10-15 → 12-04（本機逐日執行 `daily_load.sh`），現為 28,013,770 筆、最新 2026-12-04 23:40 UTC
- [x] 2026-12-05：載入器預設改為載入最近兩個 UTC 資料夾（原本只載 18 小時滿的「昨天」）；runbook 的 `LOOKBACK_DAYS` / `DBT_ARGS` 指令更正
- 現況：`bronze-daily-load`、`dbt-weekly-build`、`dbt-hourly-freshness` 自 2026-05-26 起 PAUSED；
  bronze 表最新 `measure_at` 為 2026-05-26 13:50（約 2,543 萬筆）。GCS 自 2026-10-15 起已恢復進料。
- [x] 2026-12-05：PR #12 合併（載入器在容器內算不出日期、空轉卻回報成功的修正），image `218f4bae8904`；手動執行 `bronze-daily-load-lsw86` 載入 12-03、12-04 成功
- [x] 2026-12-05：手動執行 `dbt-hourly-freshness-n244j` 通過；dbt docs 重新發布成功
- [x] 2026-12-05：三個排程皆已 `resume`（ENABLED）
- [x] 2026-12-06：bronze 排程首次自行觸發成功（02:00 台北時間，執行 `bronze-daily-load-nw9c7`）
- [ ] 確認 dbt 每週建置排程自行觸發成功：2026-12-07（一）02:30（台北時間）
- 完成條件：三個排程 ENABLED，各自最近一次執行成功，`dbt source freshness` 不再 ERROR。
- 相依：建議在任務 4 合併後再做，否則 weekly build 會再次因 `accepted_range` 失敗。

### 5b. API 與 CODiS 對帳、彙總表改用累積值、日總量的來源標示 — **完成**（2026-12-06；每小時表 2026-12-09）
- 背景：ADR-004 記載 O-A0003-001 API 的日累積終值與 CODiS 每小時 CSV 對不起來（站 `467571` 2026-04-26 日照 13.0 h vs 11.8 h；API 偏高，日照約 1–2 h/日、雨量約 1–2 mm/日），判定為 CWA 內部不一致。證據只有少數抽查，雨量沒有留下對帳表。
- [x] 2026-12-06：較大範圍對帳完成。31 個署屬站 × 5 個月（2025-09、2025-11、2026-01、2026-04、2026-11），用 CODiS 月報表逐站逐日比對。
  **結論：ADR-004 記的「API 偏高」不成立，API 的日終值與 CODiS 一致。** 雨量 API 總量為 CODiS 的 99.8%–100.1%，98.9%–100% 的站日差距在 0.5 mm 內；
  日照 API 總量為 CODiS 的 99.3%–99.7%（略低而非偏高），91%–95% 的站日差距在 0.1 小時內。API 比 CODiS 多 1 小時以上的只有 4,288 個站日中的 3 個，全在 2026-04 的 `467571`，ADR 的例子是個案。CODiS 記為雨跡的 701 個站日未納入雨量比較。詳見 ADR-004「CODiS reconciliation」。
- [x] 2026-12-06：rollup（window 加總）對 CODiS：144 筆齊全的站日，雨量回收 95.0%–98.5%、日照 98.6%–99.6%；不齊全的站日，2026-04 雨量 85.7%、2026-11 雨量 69.8%、日照 76.6%。
  落差有兩個來源，都在我們這邊：模型自己的 NULL 規則（資料齊全時仍少 1.5%–5% 雨量），以及爬蟲漏抓（前一筆缺就算不出 window）。同樣的站日以累積值取日最大值有 98.1%–99.7%。
- [x] 2026-12-06：日、週、月彙總的雨量與日照改用累積值（PR #32，使用者決定）。每站每日總量取「當日累積最大值」與「隔日 00:00 那筆的值」較大者
  （新模型 `int_measurements__daily_totals`），週與月為每日總量的加總；欄位名稱不變。正式環境完整重建成功（`dbt-weekly-build-pl4cs`，PASS=104 WARN=5 ERROR=0）。
  - 全表 204,181 個站日：雨量 876,549 → 998,721 mm、日照 93,494 → 100,445 小時。逐月看，原本的 window 加總是新值的 60%–98%；
    最差的是大雨又漏抓的月份（2025-06、2025-08 約 60%）。例：`467441` 2025-06-13 只有 55 筆，4.0 → 191.0 mm，CODiS 191.0。
  - 追加對帳（31 個署屬站）：2025-06 新值為 CODiS 的 96.9%、2025-08 為 100.0%；其餘 344 站與其他月份未對 CODiS。
  - 仍有的限制：當天後段與隔日 00:00 都缺時只能給下限（2025-06-11，29 筆；`467540` 7.0 對 CODiS 50.5），表中沒有標示；
    23,263 個站日（11%）沒有可用的隔日 00:00 值，少算最後 10 分鐘；可疑的累積值照原樣採用（約 120 個站日，不到雨量總量 0.3%）。詳見 ADR-004 的 Amendment。
  - 部署注意：`int_measurements__cleaned` 是增量表，日後再加欄位時同樣要完整重建；測試 `previous_day_total_populated` 會在未重建時失敗並擋住下游。
- [x] 2026-12-06：`stg_observations.sql` 註解與日照欄位描述裡「API 比 CODiS 高」的說法已更正（PR #32）。
- [ ] 每小時彙總仍用 window 加總，會偏低（描述已註明）。要改的話是「本小時最後一筆累積值減上一小時最後一筆」，跨午夜與缺測需另外處理。
  - 2026-12-07 使用者決定：比照日、週、月表改用累積值。
  - [x] 2026-12-07：PR #37。新模型 `int_measurements__hourly_totals`：當日累積值的累計最大值相減，含 00:00 那筆的小時另加前一天最後 10 分鐘；
    新增 `*_sum_spans_gap`（數值涵蓋超過 60 分鐘）。開發環境全歷史：雨量 876,554 → 998,727 mm、日照 93,498 → 100,449 h；
    375 站加總與日表相等。單日不等於日總量（前一天最後 10 分鐘跨到隔天第一個小時）：204,544 個站日中 8,618 個不同，236 個差超過 5 mm。
    雨量 61,985 個小時被標示（1.3%，占雨量 5.9%）。CODiS 每小時值抽查 4 個完整大雨站日，日加總差 0.6% 以內。
    未核對：被標示的小時與日照對 CODiS 每小時值。合併後需完整重建（測試 `hourly_totals_from_cumulative` 會在未重建時失敗）。
  - 2026-12-09：PR #37 合併，正式環境完整重建成功（`dbt-weekly-build-rpdwh`，PASS=123 WARN=5 ERROR=0）。正式環境每小時表 4,861,611 列，
    雨量 998,762 mm、日照 100,817 h，375 站皆與日表相等；62,376 個小時被標示，沒有有數值卻缺旗標的列。
  - 2026-12-14：之後第一次每週排程（增量）成功（`dbt-weekly-build-h77j6`，PASS=122 WARN=6 ERROR=0）；多出的警告見任務 5c 的 `C2E520`。
- [x] 2026-12-06：標示日總量的來源與可信度（PR #34，使用者決定依量測項目分開）。正式環境完整重建成功（`dbt-weekly-build-wwdct`，PASS=114 WARN=5 ERROR=0）。
  - 日表：`measure_date`（DATE）；雨量與日照各有 `*_total_basis`（`api_end_of_day`／`api_day_max`）、`*_last_valid_at`、`*_total_is_lower_bound`。
    週表、月表：`days_observed`、`precipitation_days_lower_bound`、`sunshine_days_lower_bound`。數值本身不改、不設成空值。
  - 雨量 204,181 個站日：有日終值 180,817、用當日最大值且未標記 13,379、標為下限 3,417、無總量 6,568。
    下限的 3,417 個中 2,079 個集中在七個全體測站缺結尾的日期（2024-10-10、2025-03-25、2025-05-30、2025-06-11、2026-03-06、2026-06-01，以及建置當天）。
  - 對 CODiS（31 個署屬站、7 個月）：有日終值的站日總量為 CODiS 的 100.0%、未標記的當日最大值 98.7%、標為下限的 55.4%。其他 344 站的旗標、日照旗標未對 CODiS。
  - 已知抓不到的情況：有日終值但仍比 CODiS 少 0.5 mm 以上的有 7 個站日（最大 24.5 mm）。
  - 來源值加 `api_` 前綴，是為了日後 CODiS 的值能放在自己的欄位、在 `int_measurements__daily_totals` 以測站與台北日期對接（見任務 6）。
  - 缺口邊緣的月份現在看得出來：月表 2026-06 的 `days_observed` 為 1、2026-10 為 17。
- [x] 2026-12-06：雨量欄位的 `-990`（PR #34）。氣象署資料標準 V1.05（2025-07-17）對當日降水量只列 `X`、`T`、`-99`、`-98`，沒有 `-990`；原始 API 回應裡它是字面值，至今仍在送
  （336,045 筆，幾乎全在 31 個署屬站，佔其 11.6%）；文件記載的雨跡代碼 `T` 在資料中一次都沒出現。行為像「當天到目前為止沒有可量測的雨」：前一筆從不是正值，
  之後維持 `-990` 或變成小的正值。對 CODiS：當天有 `-990` 且沒量到雨的站日，CODiS 記雨跡 834、記 0 的 465、有雨量 26。
  - 使用者決定：意義是推論而非文件記載，清理後數值維持 NULL，不轉成 0，也不標成「雨跡」。10 分鐘表新增 `precipitation_status`
    （`measured`、`code_990`、`trace`、`no_rain_6h`、`missing`、`malfunction`、`unknown`），下限旗標把 `code_990` 視為有觀測。日表不加 `-990` 計數。
  - 接受的代價：3,026 筆降雨開始時的 10 分鐘增量仍為 NULL（每小時彙總略低）；全天只有 `-990` 與缺測的日子沒有日總量（署屬站 143 個站日）。
  - 若氣象署日後記載此代碼，再改 `cwa_string_to_float`、補記 ADR-004，並以新版本重新發布分享檔。
- 對任務 6 的意義：CODiS 的日值與本資料集一致，用 CODiS 回補每小時以上的彙總在數值上站得住腳。

### 6. 處理 2026-06-01 03:03 UTC 至 2026-10-15 15:53 UTC 的資料缺口
- [x] 2026-12-06：成因、範圍、各彙總表在缺口邊緣的狀況、可否回補，寫入 `docs/runbook.md` §9
- [~] 評估是否從 CODiS 回補；若不回補，在 marts 的 `_models.yml` 與資料卡明示缺口
  - 2026-12-06 評估：CODiS 可用程式取得缺口期間的每小時與每日資料（抽查 2026-08-15：署屬站 `46…` 與 CODiS 歸為農業站的 `C2…`、`72…` 有資料，試的一個 `CA…` 站沒有）。
    只能補每小時以上的彙總，10 分鐘資料補不回來；CODiS 欄位與 API 不同，需另寫對應。
  - 2026-12-06 討論（尚未決定、未動工）：不只補缺口，改為「用 CODiS 做交叉驗證與補充」。構想：CODiS 每日值（月報表，一次請求一個站一個月）載成獨立的原始表，
    dbt 比對日總量並標出差異大的站日；補充值另放欄位或加來源欄位，不覆蓋 API 算出的數字；每小時值（一次請求一個站一天）只針對缺口或被標記的日子抓。
    估算：每日值全部歷史約 6,800 次請求；每小時值補缺口約 33,000 次、全部歷史約 200,000 次。本資料集 375 站中 CODiS 有收錄的是 242 站，其餘 133 站無法驗證或補充。
    可沿用使用者的 `CODiS_Crawler` repo（httpx 打同一個端點，目前只抓每小時、沒有節流與重試、輸出本機 CSV）。
    CODiS 是網站端點，使用條款尚未確認；一次性對帳影響小，做成定期排程或把 CODiS 的值放進對外分享的檔案前應先確認。
  - [x] 2026-12-07 使用者決定：交叉驗證的程式放在現有的天氣爬蟲（weather_crawler，即目前的 Cloud Run 服務），不另放 `CODiS_Crawler` repo。尚未動工。
  - [x] 2026-12-14：CODiS 每日報表的爬蟲端點上線（weather-crawler PR #23，`GET /v1/codis_daily`），存 `codis_daily/<YYYY-MM>/<station_id>.json`。
    直接呼叫 CODiS 的 `/api/station`，User-Agent 據實標示、依序、每次間隔 1 秒。氣象署條款：可重製並須註明出處；宣告不建議自動擷取。
  - [x] 2026-12-14：歷史回補完成。243 站 × 2024-08 至 2026-12，存入 5,525 份報表（161,575 個站日，約 1.0 GiB），無測站抓取失敗。
    另有 1,522 個站月 CODiS 回應正常但沒有資料列（多為農業站尚未啟用的月份），沒有存檔；清單在 `docs/decisions/evidence/005/empty_reports.csv`。
  - [x] 2026-12-15：決定載入方式（ADR-005）。使用者從 DMBOK 與管理角度指出第一版做法會丟資訊，改為：bronze 保留整個站日的原始 JSON；
    staging 每個量有原值、清理值、狀態、註記四欄；代碼表做成 seed `codis_special_values`；seed 沒有的負數代碼讓建置失敗。
  - [~] 2026-12-15：載入與比對實作（PR #39，待合併）。`infra/bq/codis_load.sh` 重建 `weather_raw.codis_daily`（已於 2026-12-15 手動建立一次）；`stg_codis_daily`；
    比對放在獨立模型 `int_codis__daily_comparison`，marts 與 `int_measurements__daily_totals` 都不讀 CODiS，CODiS 出問題只會停比對表。
    使用者 2026-12-15 決定：雨量在 CODiS 註記大於 0 的日子不判定（日照不篩）；容許值雨量 0.5 mm、日照 0.1 小時（曾考慮放寬日照為 0.5 小時，當天改回）；雨跡以 API 總量不超過 0.5 mm 為一致；抓取當天不比對。
    dev 上的結果（全部歷史）：雨量 110,233 個比對站日中 99.8% 一致（最差月份 99.47%）；日照（僅署屬站）20,943 個站日中 92.8% 一致，不一致的 1,515 個站日中 1,350 個差距在 0.5 小時內。
    農業站與自動站的日照無法比對：API 沒有這些站的日照總量。雨量不一致的 180 個站日中，82 個是標示為下限的日總量。
  - [ ] CODiS 欄位目前只在 intermediate 層。要不要放進對外的 marts 尚未決定（CODiS 值原定只供內部驗證）。
  - [ ] 空報表沒有留紀錄：資料裡分不出「CODiS 該月沒資料」與「沒抓」。要補的話需改爬蟲，讓空報表也存一筆。
  - [ ] 每月增量排程（Cloud Scheduler 呼叫 `/v1/codis_daily`，Terraform）尚未建立。當月報表是部分月份，下個月初需重抓。
  - [ ] `C2K300`：API 資料為 2025-09 至 2026-06，CODiS 自 2026-06 起為空報表，推測 2026-06 初停用，未細查。
  - [ ] 待決定：回補，或不回補並在 `_models.yml` 明示缺口
- [x] 2026-12-06：缺口內 10 分鐘、每小時、每日表皆 0 列，沒有全 NULL 的假日列。
  跨缺口邊緣的桶有列且除 `observation_count` 外看不出異常：日 2026-06-01（65 筆）、2026-10-15（1 筆）；週 06-01 那週（65）、10-12 那週（425）；
  月 2026-06（65，平均雨量 0.1 mm，看起來像乾月）、2026-10（2,054）。目前沒有測試或欄位標示這些不完整的桶。
  2026-12-06 更新：週表、月表已有 `days_observed` 與下限天數（PR #34，見任務 5b），這些桶現在可從欄位辨識；每小時表仍只有 `observation_count`。
- 完成條件：缺口有文件、下游消費者不會誤讀。

### 5c. 型別與資料品質檢視（2026-12-06）
- [x] bronze 每日載入不再自動判斷型別（PR #28）：原本數字樣的字串會被改寫（站碼 `09007` 變 `9007`、雨量 `2.0` 變 `2`）。改用 `infra/bq/schemas/observations.json`。
  已重新載入 77 天（2026-05-09 → 06-01、10-15 → 12-06）；查核少了前導零的代碼 0、被改寫的字串 0。
- [x] 測站座標（PR #29、#30）：新增 `weather_raw.observation_stations`（取自觀測檔的測站屬性，一站一列，370 站），測站維度表加入這個來源。
  10 分鐘表中無座標的由 107 站降為 2 站、18,942 列。
- [x] 站別（PR #31，使用者決定以 CODiS 清單為主）：`cwb` → 署屬有人站、`auto` 且站碼 `C0` → 自動氣象站、`C1` → 自動雨量站、`agr` → 農業站，清單沒有的 → 其他。
  10 分鐘表 375 站：農業站 210、其他 133、署屬有人站 31、自動氣象站 1。維度表與事實表用同一條規則。
- [x] 感測器旗標（PR #31）：`has_*_sensor` 改由資料決定（該站在本資料集有無該項目的值），原本依站別推定有 6 處錯誤。高山站沒有海平面氣壓，旗標為假。
- [x] 2026-12-06：日表新增 `measure_date`（DATE）（PR #34）。週表、月表仍只有 `measure_at`（台北午夜的 TIMESTAMP，以 UTC 顯示會是前一天 16:00）。
- [ ] 紫外線指數異常：`467540` 在 2025-07-17 有 17–22 的值且含夜間；全表有 85 列在夜間的紫外線值大於 0。未處理。
- [ ] 雨量站清單有分頁，爬蟲只存了前 1,000 筆。
- [ ] `rain_fall_stations` 的 bronze 站碼欄位是 INT64，12 站的代碼少了前導零。
- [ ] 還有 2 站沒有座標（`C2H9W `、`CAN030`），原始檔不在 bucket 裡。
- [x] 2026-12-07 使用者決定：站別以 CODiS 為準。CODiS 列為 `agr` 的 6 個 `CA` 開頭測站維持農業站，不改；CODiS 沒有收錄的 `CA` 站維持「其他」。
- [ ] 2026-12-14 發現：測站 `C2E520`（苗栗縣大湖，農業站）最後一筆觀測是 2026-12-12 00:00（台北），之後沒有資料；日表由每天 363 站變為 362 站。
  其他 362 站正常，推測是 CWA 端該站停止回報，未查證。影響：`anomaly_fct_measurements_daily_rowcount`（警告等級，不會讓排程失敗）
  在 2026-12-14 的每週排程出現 1 筆；基準期每天都是 363、標準差接近 0，少 1 站就超過 3 個標準差，該站持續缺席期間可能每週都會出現。
  待決定：是否調整這個檢查（例如加上最小差異門檻）。

---

### 6b. 原始檔每月封存到備份 bucket（issue #20，2026-12-06 完成並關閉）
- 目的：`gs://side-project-weather-data` 是原始資料唯一副本、沒有版本控管；每月把小檔打包成一個 Parquet 存到另一個地區的備份 bucket。
- [x] 2026-12-06：封存 Job（`infra/archive/`）、還原工具、Terraform（備份 bucket、服務帳號、Job、排程、告警涵蓋）、CI/CD、runbook §8
- [x] 2026-12-06：以真實的 2026-11 整月做本機 dry run：4,309 個檔、1.94 GiB → 29.8 MiB（67 倍），記憶體峰值 340 MB；BigQuery 可載入並解析 payload；還原 2026-11-19 的 142 個檔與原檔逐位元組相同
- [x] 2026-12-06：PR #21 合併、`terraform apply`（新增 9、修改 3、刪除 0）。備份 bucket `gs://side-project-weather-data-backup` 在 `ASIA-EAST1`、`STANDARD`、版本控管開啟
- [x] 2026-12-06：在 Cloud Run 上封存 2026-11（65 秒，4,309 個檔 → 29.9 MiB）。從備份 bucket 下載後整月還原，4,309 個檔的大小與 CRC32C 全部與來源相同；同月重跑回報「already archived」且未寫入任何物件
- [x] 2026-12-06：回補完成。2025-06 → 2026-06、2026-10 共 14 個月各執行一次，全部成功（2026-07、08、09 沒有資料，未執行）。連同 2026-11 共 15 個月、57,292 個檔、23.04 GiB → 377 MiB（62.5 倍）。以 15 份清單檔對來源 bucket 完整列表逐檔比對：缺 0、內容不同 0
- [x] 2026-12-06：BigQuery 以 hive 分區外部表讀備份 bucket 成功（`year`、`month` 自動成為欄位，4,309 列、payload 可解析）
- [x] 2026-12-06：回補時讀取了 Archive 25,307、Coldline 25,335、Nearline 3,068 個來源檔，皆正常
- [ ] 2027-01-03 10:00（台北）排程首次自行觸發，封存 2026-12；確認成功
- 未決（issue #20 關閉時留下，要做再另開 issue）：是否封存 `weather_station/`、`rain_fall/`（約 10 MB，目前仍只有來源 bucket 一份）；封存後小檔是否設期限刪除

## P2 — 爬蟲健壯性

### 7. retry decorator 只對可重試錯誤重試
- 現況：`weather_crawler/decorators.py` 對所有非 200 重試 5 次，遇到 400/401 白等約 15 秒。
- [ ] 只對 5xx 與連線錯誤重試，4xx 直接失敗並記錄
- [ ] 補單元測試

### 8. GCS 上傳偶發逾時 — **完成**（2026-12-05）
- 成因：上傳是 FastAPI BackgroundTasks，在回應送出後才執行；Cloud Run 在沒有請求時節流 CPU，剛啟動的實例第一次連 GCS 就卡到逾時。
  2026-12-05 在新舊兩個版本的冷啟動上都重現（`00019` 08:13 UTC 未完成；`00018` 08:16 的抓取於 08:19 上傳失敗），與 2026-10-15 那次相同。
- [x] 2026-12-05：weather-crawler PR #22，三個端點改為回應前完成上傳；上傳失敗回 500，由 Cloud Scheduler 重試。版本 `00020` 冷啟動實測 9.7 秒內完成並存檔。
- [x] 2026-12-05：新增兩個爬蟲告警（`terraform/crawler_alerts.tf`，已 apply）：「40 分鐘沒有新觀測存入」與「10 分鐘內 3 次以上非 2xx 回應」。
      背景：過去 30 天有 21 次請求失敗（6 天）無人知曉；6–10 月的中斷也是同一個盲點。

### 8b. 爬蟲漏抓觀測時間點（2026-12-05 發現）
- 現況：GCS 每天約 143 個檔案都在，但其中只有約 126 個不同的觀測時間（10-16 至 12-04 平均 126.5，為 144 的 88%；2026-01 平均 143.6）。
  抽查 2026-11-19：142 個檔案只含 103 個不同 `ObsTime`。CWA 發布延遲在約 13–23 分鐘間浮動，API 只回最新一筆，
  每 10 分鐘抓一次（`3-59/10`）就會連抓到同一筆而漏掉下一筆。漏掉的時間點無法事後補回。
- 影響：缺的時間點使相鄰觀測間隔超過 15 分鐘，`*_10min_window` 變 NULL，rollup 雨量與日照進一步偏低。
  （2026-12-06 起日、週、月彙總改用累積值，不再受此影響；每小時彙總仍受影響。見任務 5b。）
- **成因（2026-12-05 確認）**：CWA 部分觀測的發布時間晚於 T+13 分鐘（多為每小時 :30，其次 :00、:10 那幾筆）。API 只回最新一筆，
  爬蟲在第 3 分抓到的仍是上一筆，下一次抓取時 CWA 已跳到再下一筆。原始檔逐檔比對：2026-01-15 延遲全為 13 分（144/144）；
  2026-05-22 有 28 次延遲 23 分；2026-11-19 有 43 次。2026-03 起零星出現，約 05-20 起每天發生。
- **修法（使用者 2026-12-05 決定）**：每 5 分鐘抓一次；物件改以觀測時間（UTC）命名，內容相同就不再存，內容不同另存為 `<HH_MM>.rev-<sha8>.json`；
  為此授予爬蟲帳號 bucket 的 `roles/storage.objectViewer`。
- [x] 2026-12-05：Terraform 新增 `crawler_bucket_viewer` 並 apply（1 筆新增）
- [x] 2026-12-05：weather-crawler PR #21（去重邏輯）與 #22 合併，版本 `00020` 上線；實測新觀測存為 `08_20.json`、重複抓取記錄「Skipped duplicate」
- [x] 2026-12-05 08:36 UTC：排程 `weather-crawler-weather-10min` 改為 `3-59/5`（名稱未改）
- 附註：切換過程損失 08:00 UTC 前後 1–2 個觀測時間點；2026-12-05 之後的資料夾會同時有舊的抓取時間檔名與新的觀測時間檔名。
- [x] 2026-12-06：確認修訂檔（`.rev-<sha8>.json`）在 bronze 與 dbt 的處理正確，最後採用的是修訂後的版本。
  - 修訂內容：上線後 21 小時內有 9 個修訂檔，8 個在整點。抽查兩組（12-05 18:50、12-06 00:00 UTC）：各 363 站、同一 `ObsTime`，
    修訂檔比原檔晚 5 分鐘抓到，只有 1–2 站（469020、468100）的欄位由 `-99` 補成實際值。未見既有數值被改成另一數值；其餘 7 個未開檔。
  - bronze：每日載入讀 `*.json`，修訂檔一併載入；同一 (station_id, measure_at) 依檔內 `ingested_at`（抓取時間）取最新一筆，修訂檔勝出。
    查表確認三筆的 `ingest_at` 為修訂檔時間、值為補上後的值。
  - dbt：不做版本選擇，沿用 bronze；`fct_measurements_10min` 以 (station_id, measure_at) 合併、回看 10 天。mart 中同三筆亦為修訂後的值。
  - 限制一：每日排程只載入「前天與昨天」兩個資料夾，觀測後兩天以上才出現的修訂不會被載入（目前所見皆在 5 分鐘內）。
  - 限制二（既有行為，與修訂檔無關）：原檔雨量 `2.0` 在 bronze 與 mart 的 `_raw` 欄位存成 `2`，因每日載入自動判斷型別後再轉回字串；數值相同、字面不同。
    2026-12-06 已修正（PR #28，見任務 5c）。
- 2026-12-06 期中檢查：2026-12-05 08:40 至 2026-12-06 05:50 UTC 的 128 個觀測時間全部都有（128/128）。整天的檢查待 12-07 08:00（台北）後進行。
- [x] 2026-12-07：上線後第一個完整的一天（臺灣時間 2026-12-06）有 144 個不同觀測時間（144/144）；切換當天 12-05 為 142。已回到 140 以上，排程不需再加密。
  同日 02:30（台北）的 dbt 每週排程自行觸發並成功（`dbt-weekly-build-blmmm`，PASS=114 WARN=5 ERROR=0），是 PR #32、#34 後第一次增量執行。

- 2026-12-08 CWA 發布中斷（非爬蟲問題）：API 自 09:30 UTC 的觀測後停止更新，約 17:16 UTC 恢復，共約 7 小時。告警「Crawler — no new observation stored for 40 min」
  開啟兩個事件（10:32、10:42 UTC），恢復後自動關閉；同一告警開啟兩次的原因未查出。期間排程每 5 分鐘觸發、服務皆回 200，日誌為「Skipped duplicate」；
  11:33 UTC 直接呼叫 API 確認 363 站的觀測時間皆為 17:30（台北）。結果：臺灣時間 2026-12-08 只有 107 個觀測時間、12-09 有 138 個，這段補不回來。
  12-07、12-10 至 12-12 皆 144 個，12-13 為 143 個。
---

## P3 — 求職導向（依 `docs/portfolio_gap_analysis.md` 的「三件事」）

### 9. Workload Identity Federation 遷移
- 現況：`docs/wif_migration.md` 為 Draft，2026-05-11 後未更新；GHA 仍用 SA JSON key。
- [ ] 依文件 Step 1–5 執行，或至少把設計寫成正式 ADR（編號 006；005 已用於 CODiS）
- 完成條件：GHA 以 WIF 認證，SA key 刪除；或該 ADR 合併。

### 10. Cloud Monitoring dashboard 與 `docs/slo.md`
- [ ] 一個 dashboard 涵蓋：爬蟲成功率、GCS 每日檔案數、bronze 延遲、dbt test 失敗數
- [ ] 一頁 SLO 文件定義 freshness 與正確性目標
- 備註：這次事故若有「GCS 每日檔案數 < 140」的告警，缺口不會拖四個半月。
- 2026-12-05 進度：爬蟲的告警已建立（見任務 8），等同補上這個備註要的訊號；dashboard 的爬蟲面板與 SLO 文件尚未做。

### 11. ADR 補齊
- 現有：001 STRING sentinels、002 dual-column staging、003 contracts（Proposed）、004 cumulative semantics、005 CODiS 每日報表保留原值（2026-12-15）。
- [ ] ADR-006：WIF（可與任務 9 合併）
- [ ] ADR-007：候選題目為「為何用 Cloud Run Job 而非 Composer/Dataflow」或「bronze 層保留 CWA 原值的治理邊界」

### 12. 升級到 dbt v2（2026-12-05 評估）
- 現況：dbt 專案本身不需修改即可在 v2 建置；要改的都在外圍。
- [x] 2026-12-05：升到 dbt-core / dbt-bigquery 1.12，CI 加上 `dbt parse --use-v2-parser`（PR #17）
- [x] 2026-12-06：1.12 的 image 首次在正式環境建置（手動執行 `dbt-weekly-build-sr5zp`，增量）：dbt 1.12.8，PASS=73 WARN=5 ERROR=0。同時手動載入 2026-12-05、12-06 兩個 bronze 資料夾，marts 更新到 2026-12-06 04:10 UTC
- [x] 2026-12-05：dbt 2.0.14 在 `--target dev` 實跑 `build --full-refresh` 成功（78 項：72 通過、6 警告，1 分 12 秒）。與正式環境（v1 建置）比對：10 分鐘事實表、intermediate、維度表內容完全相同；四個彙總表列數相同，浮點欄位最大差 1e-12。分區、clustering、欄位描述皆一致。profile 的 `priority` / `job_retries` / `job_execution_timeout_seconds` 被接受。
- 實跑確認會壞的地方：
  - [ ] `--no-use-colors` 在 v2 只剩警告（dbt1700），改用環境變數 `NO_COLOR=1`（`entrypoint.sh`、兩個 workflow）
  - [ ] `terraform/observability.tf`：v2 的失敗行是 `Failed test  <name> (...)`，不含 `FAIL <n> `，現有比對式不會命中，告警會無聲失效；改比對 `Failed test`
  - [ ] `dags/cwa_source_freshness_v_2_0_0.py`：v2 的 `sources.json` 是緊湊格式且狀態首字大寫（`"status":"Pass"`），現有 `grep '"status": "error"'` 永遠不會命中；改用 dbt 的結束碼或解析 JSON
  - [ ] `build_dbt_docs.yml`：v2 的 `docs generate` 產出 `index.html` + `assets/` + `info_schema/`，沒有 `catalog.json`（加 `--write-catalog` 也沒看到）；改為發佈整個靜態網站，但不要連 `compiled/`、`run/` 一起發佈
  - [ ] v2 會自行在 `.gitignore` 加上 `dbt_internal_packages/`，先手動加入
- 2026-12-05 追加驗證（皆通過）：
  - [x] GitHub runner：`pip install dbt` 可安裝 2.0.14；`method: oauth` 以 CI 服務帳號金鑰檔認證成功；`--target ci` 取樣建置 78 項（72 通過、6 警告）。草稿 PR #19，已關閉未合併。
  - [x] Cloud Run：linux/amd64 image（`python:3.11-slim` + `pip install dbt`）以 `dbt-runner` 服務帳號經 metadata server 認證成功，`debug` 與 `source freshness --target stg` 皆成功。臨時 Job `dbt-v2-test`、image tag `dbt-weather:v2-test`。
  - [x] BigQuery 驅動預載：build 階段跑一次 `dbt debug`（認證失敗也無妨）即會把驅動下載到 `/root/.cache/com.getdbt/adbc/`；斷網的容器可正常 parse。
  - [x] Airflow：Airflow 2.11.0 + cosmos 1.16.0 + dbt 2.0.14 可解析全部 DAG（轉換 DAG 24 個 task、11 個 model）；cosmos 對 `dbt ls` 自動改走 subprocess。
- 效能比較（2026-12-06，本機、`--target dev`、v1 = 1.12.8、v2 = 2.0.14，取中位數）：parse 4.2 秒 → 1.9 秒、docs generate 9.3 秒 → 4.7 秒；但完整建置 62 秒 → 68 秒、增量建置 55 秒 → 65 秒，v2 反而慢 10–16%。BigQuery 端的 job 數、計費量、查詢總時間兩者相同，差距在 dbt 排程查詢的方式。結論：升 v2 的理由不是速度。
- 升級時要一併處理：
  - [ ] 安裝改為單一套件 `dbt`（或 Apache 2.0 的 `dbt-oss`，尚未測試），Dockerfile 加上驅動預載
  - [ ] cosmos 1.16 以上要求 Airflow 2.11 以上，`dev/airflow_bootstrap.sh` 的 Airflow 2.10.3 要一起升；未受 constraint 約束的第二段安裝會把 `cryptography` 升到與 Airflow 2.11 不相容的版本（cosmos 寫快取時報 `MultiFernet ... is_encrypted`），需釘住
- 尚未驗證：
  - [ ] 轉換 DAG 在 v2 下實際執行（watcher 模式；DAG 寫死 `stg`，未在正式資料上試）
  - [ ] v2 image 在 Cloud Run 上跑完整的每週建置（目前只跑了唯讀指令）
- 順帶發現（與 v2 無關的既有問題，v2 才會警告）：`models/staging/_models.yml` 的 `stg_observations` 仍記載 `precipitation_raw`、`precipitation`、`sunshine_duration_10min_raw`、`sunshine_duration_10min` 四個已不存在的欄位，實際的 `*_daily_cumulative(_raw)` 與 `*_10min_window` 六個欄位沒有描述。
  - [ ] 更正 staging YAML 的欄位名稱與描述

---

## 不做（引自 portfolio_gap_analysis.md 的反優先清單）
- 增加更多 dbt models / fact tables
- 更複雜的 GHA 編排
- 前端或視覺化層
- 改用 Composer 或 Dataflow
