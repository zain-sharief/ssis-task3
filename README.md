# Task 3 · Customer JSON pipeline in SSIS

`CustomerJson.dtsx` imports the supplied `customer_data.json` into `dbo.Customers` on SQL Server. The input is a UTF-8 JSON array. The package reads it directly with SQL Server's built-in JSON functions.

## Project files

| Path | Purpose |
| --- | --- |
| `CustomerJson.dtsx` | SSIS package with a three-task control flow, a Derived Column transformation, and a Conditional Split |
| `customer_data.json` | Source customer records |
| `sql/setup.sql` | SQL Server tables, indexes, staging procedure, and publication procedure |
| `sql/results.sql` | Batch counts, customers by region, and validation errors by reason |
| `screenshots/` | Visual Studio control flow and data flow, plus the SSMS results grid |

## Run on Windows

1. Install SQL Server, SQL Server Management Studio (SSMS), Visual Studio with the SQL Server Integration Services Projects extension, and Microsoft OLE DB Driver 19 for SQL Server. Use the driver bitness that matches the SSIS runtime. [Microsoft SSDT setup](https://learn.microsoft.com/en-us/sql/ssdt/)
2. Place the JSON file at a path SQL Server can read, such as `C:\CustomerSSIS\customer_data.json`. Create a writable checkpoint directory on the SSIS host, such as `C:\CustomerSSIS\work`.
3. Create the demo database in SSMS. Select it in the query editor and execute `sql/setup.sql`.

   ```sql
   CREATE DATABASE CustomerEtlDemo COLLATE Latin1_General_100_CI_AS_SC_UTF8;
   ```

4. In Visual Studio, create an **Integration Services Project**, set **TargetServerVersion** to SQL Server 2022, and use **SSIS Packages → Add Existing Package → File System** to import `CustomerJson.dtsx`.
5. Open **Parameters** and configure the three values below. Use a connection string valid for your SQL Server instance and certificate configuration.

   | Parameter | Value |
   | --- | --- |
   | `pJsonPath` | Absolute path to the JSON file as seen by SQL Server. The variable `User::InputJsonPath` supplies this value to the first Execute SQL Task. |
   | `pSqlConnectionString` | OLE DB connection string for `CustomerDatabase`. The package uses provider `MSOLEDBSQL19`. |
   | `pCheckpointFile` | Full path to the checkpoint file on the SSIS host, such as `C:\CustomerSSIS\work\CustomerJson.chk`. |

6. Save, right-click `CustomerJson.dtsx` in Solution Explorer, and choose **Execute Package**. After it completes, run [`sql/results.sql`](sql/results.sql) in `CustomerEtlDemo`.

## Control flow

1. **01 Extract JSON to staging** calls `dbo.StageCustomerJson`. SQL Server reads the file with `OPENROWSET`, validates the array using `OPENJSON`, and stages the parsed records with their source row numbers.
2. **02 Normalize and route customers** reads the staged rows with an OLE DB Source. **Derived Column** trims and uppercases IDs and trims and lowercases emails. **Conditional Split** sends rows with an empty `ValidationError` to `dbo.CustomerValid` and routes the remaining rows to `dbo.CustomerRejected`.
3. **03 Publish customers and errors** calls `dbo.PublishCustomerBatch`. It reconciles the staged branches, inserts new customers, updates changed customers, and writes rejected records to `dbo.ErrorLog`.

## Validation and error handling

| Field | Rule |
| --- | --- |
| Customer ID | Required. Trim and uppercase. Allow up to 50 ASCII letters and digits. Keep the first otherwise-valid occurrence of a repeated ID in file order. |
| Name | Required after trimming. Allow up to 200 UTF-16 code units. |
| Email | Optional. Store blank values as SQL `NULL`. Apply a basic format check and a 254-code-unit limit to supplied values. |
| Join date | Required. Accept `YYYY-MM-DD`, `YYYY/MM/DD`, and `YYYY-MM-DDTHH:MM:SSZ`. Store the result as a SQL `date`. |
| Loyalty points | Default missing or null values to zero. Require a nonnegative SQL `int`. |
| Region | Normalize North, South, East, and West. Use Unknown for missing, blank, or explicitly unknown values. Reject other supplied values. |

The error log records the source path, file hash, source row number, customer ID when available, and rejection reasons. A row can have several reasons. SQL Server records file-level failures when the database is reachable. The SSIS Progress tab provides runtime error details.

## Checkpoints and restart

The package sets `SaveCheckpoints=True` and `CheckpointUsage=IfExists`. Each control-flow task sets `FailPackageOnFailure=True`. For a retry of the same batch, keep the staging tables and checkpoint file in place. SSIS can skip completed tasks and reruns a failed Data Flow Task from its start. The demo uses a single shared staging area, so run one batch at a time.

## Verified results

The Visual Studio screenshots show a successful package execution and the data flow routing 105 records. The SSMS screenshot confirms the totals below.

| Source rows | Accepted | Rejected | Customers published | Validation log rows |
| ---: | ---: | ---: | ---: | ---: |
| 105 | 60 | 45 | 60 | 45 |

The accepted rows were distributed as East 7, North 6, South 7, Unknown 29, and West 11.

## Scaling

JSON parsing and validation are set-based in SQL Server. The data flow carries only the columns needed for normalization and routing and uses fast-load destinations. For higher volumes, split input into bounded batches and tune destination commit sizes based on throughput and transaction log usage. For concurrent processing, key staging tables by batch ID, give each execution a separate checkpoint path, and coordinate writes to shared customer keys. Very large files can be chunked upstream or ingested in a line-oriented format.
