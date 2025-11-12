# Mongo-to-MSSQL 客戶資產彙整 PoC

此專案示範 3 家子公司的客戶資產資料如何從 MongoDB 彙整後，透過 Apache NiFi 寫入 MSSQL，完成從半結構化原始資料到關聯式資料表的整合流程。

## 背景與流程
- 子公司（銀行 / 證券 / 保險）將各自的客戶資產放在 MongoDB，不同 collection（`bank_raw`、`securities_raw`、`insurance_raw`）。
- NiFi `RunMongoAggregation` 觸發 `asset_aggregation` pipeline，將上述資料整合成 `asset_staging` collection。
- 另一個 NiFi workflow 監看 `asset_staging`，把最新資料轉成 SQL 語句，寫入 MSSQL 的 `CustomerAssetUnified` 表。

資料流概念：

```
bank_raw / securities_raw / insurance_raw
            │ (NiFi RunMongoAggregation / asset_aggregation)
            ▼
        asset_staging (Mongo)
            │ (NiFi GetMongo → SplitJson → PutSQL)
            ▼
   data_api.dbo.CustomerAssetUnified (MSSQL)
```

## 專案目錄重點
- `docker-compose.yml`：啟動 Mongo replica set、MSSQL、NiFi、NiFi Registry、SFTP。
- `init-repl.sh` + `mongo-key/keyfile`：自動建立 `rs0` replica set 並啟用 keyfile 認證。
- `Mongo_Aggregation_Pipeline-version-3.json`：NiFi `RunMongoAggregation` Process Group 匯出檔。
- `Mongo_to_Mssql-version-6.json`：NiFi Mongo → MSSQL workflow 匯出檔。
- `store_pipeline.md`：將 `asset_aggregation` pipeline 存入 `pipeline_store` collection 的範例指令。
- `Create_CustomerAssetUnified_Table.sql`：目標 MSSQL 資料表 schema。
- `mssql-jdbc-12.6.1.jre11.jar`：NiFi 連 MSSQL 需放入 `lib/` 的 JDBC driver。
- `nifi-control-basic.sh`：可從 CLI 透過 NiFi REST API 啟停 Processor。
- `nifi_excute_mongo_aggregation_pipeline_workflow.png`、`nifi_mongo_to_mssql_workflow.png`：兩個流程的設計圖。

## 先決條件
1. Docker / Docker Compose（Compose v2 語法）。
2. 機器上要能以 27017、1433、8443、18080、2222 等埠號啟動容器。
3. `mongo-key/keyfile` 權限需維持 `400`，否則 MongoDB 會拒絕 keyfile。
4. 需有可登入 MSSQL 的 `sa` 密碼（預設 `YourStrong@Passw0rd`，可在 `.env` 或 compose 參數覆寫）。

## 快速啟動
```bash
# 1. 啟動所有容器
docker compose up -d

# 2. 確認 Mongo replica set 已初始化（init-repl 會自動跑）
docker logs poc-mongo

# 3. 將 MSSQL JDBC driver 拷貝進 NiFi（只需第一次）
docker cp mssql-jdbc-12.6.1.jre11.jar poc-nifi:/opt/nifi/nifi-current/lib/
docker restart poc-nifi

# 4. 於 Mongo 建立 pipeline（必要時）
mongosh --host localhost --port 27017 -u mongo -p mongo --authenticationDatabase admin
#  ↑ 進入 shell 後，貼上 store_pipeline.md 內的 insertOne 指令

# 5. 透過瀏覽器登入 NiFi
#    URL: https://localhost:8443/nifi
#    帳密: admin / adminadminadmin
```

NiFi Registry 介面位於 `http://localhost:18080/nifi-registry`，可用來版本化與匯入兩個流程。

## NiFi 流程匯入與設定

### 1. Mongo 資產彙整 (`Mongo_Aggregation_Pipeline-version-3.json`)
- 主要 Processor：`RunMongoAggregation`，內建整段 `asset_aggregation` pipeline。
- Aggregation 會：  
  1. 以 `traceId` 聚合三家原始 collection。  
  2. 建立 `components` 與 `assets` 陣列，計算匯率、`amountInBase`、`totalAssetValue`。  
  3. `$merge` 進 `asset_staging`，僅在未存在時插入資料。  
- Controller Service：
  - `MongoDBControllerService`：設定 `#{mongo.urlinfo}`（例如 `mongodb://mongo:mongo@poc-mongo:27017/assetdb?authSource=admin`）。
  - `JsonTreeReader` 採自動 schema。
- 請先依 `store_pipeline.md` 將 pipeline 定義寫進 `db.pipeline_store`，以利未來查閱與調整。

#### Processor 設定重點
- `GetMongo`：`Mongo Collection Name = #{mongo.pipeline_store}`、`Query = { "name": "#{mongo.asset_pipeline}" }`、`Limit = 1`，並採 Extended JSON / UTF-8，以確保只載入指定的 pipeline。
- `SplitJson`：`JsonPath Expression = $`，整份 pipeline 文檔拆為單一 FlowFile，供後續解析。
- `EvaluateJsonPath`：`Destination = flowfile-attribute`，`query = $.pipeline`，把 pipeline 內容存成 `${query}` 屬性。
- `RunMongoAggregation`：`Query = ${query}`，`Allow Disk Use = true`，`Batch Size = 100`，`Date Format = yyyy-MM-dd'T'HH:mm:ss'Z'`，並透過 `MongoDBControllerService` 寫回 `asset_staging`。

### 2. Mongo → MSSQL (`Mongo_to_Mssql-version-6.json`)
Workflow 依序包含：
1. `GetFile` 讀取 `#{mongo.state_path}/mongo_query_state.txt` 中最後處理時間。
2. `ExtractText` + `EvaluateJsonPath` 取得 `last_query_time`。
3. `GetMongo`（綁定 `MongoDBController`）只抓 `aggregatedAt > last_query_time` 的 `asset_staging` 資料。
4. `SplitJson` 將 `assets` 陣列拆成單筆 FlowFile。
5. `EvaluateJsonPath` 取欄位成 attribute，`ReplaceText` 轉成 `DELETE + INSERT` SQL。
6. `PutSQL`（使用 `MSSQL-DBCPConnectionPool`）寫入 `data_api.dbo.CustomerAssetUnified`。
7. `PutFile` 更新 `mongo_query_state.txt`，方便下一輪增量查詢。

> 提示：啟動流程前先在 `${mongo.state_path}` 建立 `mongo_query_state.txt` 並填入起始時間，例如 `2024-01-01 00:00:00`。

#### 參數與 Controller Service
請在 NiFi Parameter Context 中建立以下 key，供兩個流程共用：

| 參數 | 用途 / 範例值 |
| --- | --- |
| `mongo.urlinfo` | `mongodb://mongo:mongo@poc-mongo:27017/?authSource=admin` |
| `mongo.database` | `assetdb` |
| `mongo.collection` | `asset_staging` |
| `mongo.pipeline_store` | `pipeline_store`（儲存 aggregation 定義的 collection） |
| `mongo.asset_pipeline` | `asset_aggregation`（或自訂 pipeline 名稱） |
| `mongo.state_path` | `/opt/nifi/state`（記得在主機掛載對應目錄） |
| `mssql.url` | `jdbc:sqlserver://poc-sql:1433;databaseName=data_api` |
| `mssql.driver_class_name` | `com.microsoft.sqlserver.jdbc.SQLServerDriver` |
| `mssql.driver_location` | `file:/opt/nifi/nifi-current/lib/mssql-jdbc-12.6.1.jre11.jar` |
| `mssql.data_api_user` / `mssql.data_api_password` | 寫入 `data_api` schema 的帳號密碼 |

匯入流程後，啟用下列 Controller Service：
- `MongoDBControllerService`（兩個流程皆有對應服務）。
- `MSSQL-DBCPConnectionPool`（NiFi → MSSQL workflow 使用）。

#### Processor 設定重點
- `GetFile`：`Input Directory = #{mongo.state_path}`、`File Filter = mongo_query_state.txt`、`Keep Source File = true`，以 2 秒輪詢狀態檔。
- `ExtractText`：`last_query_time = ^(.*)$`，把檔案全文存回 attribute。
- `EvaluateJsonPath (3_1_1)`：`last_mongo_query = $.aggregatedAt.$date`，從最新 FlowFile 取得時間戳。
- `ReplaceText (3_1_2)` + `PutFile (3_1_3)`：以 `${last_mongo_query}` 覆寫 `mongo_query_state.txt`，`Conflict Resolution Strategy = replace`。
- `GetMongo`：Query 僅抓 `aggregatedAt > ${last_query_time}` 的 `asset_staging`，並綁定 `#{mongo.collection}`。
- `SplitJson (3_2_1)`：`JsonPath Expression = $.assets[*]`，拆成單筆資產。
- `EvaluateJsonPath (3_2_2)`：把 `customerId`、`assetName`、`exchangeRate`、`traceId` 等欄位寫成 attribute。
- `ReplaceText (3_2_3)`：以 `DELETE + INSERT` SQL 模板，搭配 `:trim():equals(""):ifElse("NULL", value)` 防止空字串寫入數值欄位。
- `PutSQL`：`JDBC Connection Pool = MSSQL-DBCPConnectionPool`、`Batch Size = 100`、`Database Session AutoCommit = true`，以確保批次寫入效率。

### 3. NiFi 控制腳本
`nifi-control-basic.sh` 可在 CI/CD 或本機腳本中操作 Processor 狀態：

```bash
./nifi-control-basic.sh https://localhost:8443 2f1acae2-019a-1000-c29e-d35260d719d4 RUNNING admin adminadminadmin
```

腳本流程：先透過 `/nifi-api/access/token` 登入，查詢 Processor revision，再呼叫 `/run-status` 調整狀態。

## MSSQL 目標資料表
`Create_CustomerAssetUnified_Table.sql` 建立的 `CustomerAssetUnified` 主要欄位：
- `CustomerId`、`Source`、`SourceStatus`：對應子公司來源與狀態。
- `AssetName`、`AssetType`、`Currency`、`BaseCurrency`、`AmountInBase` 等資產資訊。
- `Balance / MarketValue / Coverage / PolicyNumber / RiskLevel / Symbol` 等領域欄位。
- `TraceId`、`PayloadRefId`、`AggregationStatus`：追蹤 Mongo 原始資料與彙整狀態。

NiFi 中的 `ReplaceText` 會先刪除同一 `CustomerId` 且 `TraceId` 不同的舊資料，再插入當前批次，確保客戶資料保持最新。

## 參考圖示
- `nifi_excute_mongo_aggregation_pipeline_workflow.png`：RunMongoAggregation Process Group。
- `nifi_mongo_to_mssql_workflow.png`：Mongo → MSSQL workflow。
- `Mongo_Aggregation_Pipeline_Processors/`：逐一列出流程中 `GetMongo`、`SplitJson`、`EvaluateJsonPath`、`RunMongoAggregation` 的設定截圖，可用來比對參數是否一致。
- `Mongo_to_Mssql_Processors/`：包含 `GetFile`、`ExtractText`、`EvaluateJsonPath`、`ReplaceText`、`PutFile`、`SplitJson`、`PutSQL` 等 Processor 的設定截圖，必要時可依檔名順序核對配置。
