# 資料庫 SQL 紀錄

這個資料夾是記帳系統在 Supabase 上執行過的 SQL，依照執行順序編號。

- 每一份只描述「這次要新增或修改什麼」，一層一層疊上去
- 都是可以安全重跑的寫法（`if not exists`、`create or replace`、`on conflict do nothing`）
- 要在新的 Supabase 專案重建，依照編號順序全部在 SQL Editor 執行一次即可
- 捷徑密碼不在這裡：第 01 份執行時會自動產生，存在資料庫的 `private.app_secret`

| 檔案 | 內容 |
|---|---|
| 01_記帳.sql | 記帳資料表、捷徑新增一筆、刪除上一筆 |
| 02_分類與網頁API.sql | 分類表、分類管理、網頁查詢／修改／刪除 |
| 03_繳費提醒.sql | 帳單、繳費紀錄、自動扣款、每日檢查 |
| 04_ApplePay與週報.sql | Apple Pay 記帳、商家對應、每週摘要 |
| 04a_ApplePay測試_可略過.sql | 測試用，重建時可略過 |
| 05_ApplePay簡化.sql | Apple Pay 不認得的店先記「未分類」，改分類後自動記住 |
| 06_固定支出.sql | 分類可設定日常／固定支出 |

之後每次改資料庫，新增一份下一個編號的檔案。
