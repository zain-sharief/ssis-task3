/*
Run against a dedicated SQL Server 2022 demo database. To create one:
CREATE DATABASE CustomerEtlDemo COLLATE Latin1_General_100_CI_AS_SC_UTF8;
Run this script in CustomerEtlDemo. It can be rerun after a setup error.
*/
SET NOCOUNT ON;
GO

IF OBJECT_ID(N'dbo.Customers', N'U') IS NULL
CREATE TABLE dbo.Customers (
    CustomerId      nvarchar(50) COLLATE Latin1_General_100_BIN2 NOT NULL PRIMARY KEY,
    CustomerName    nvarchar(200) NOT NULL,
    Email           nvarchar(254) NULL,
    JoinDate        date NOT NULL,
    LoyaltyPoints   int NOT NULL CHECK (LoyaltyPoints >= 0),
    Region          nvarchar(20) NOT NULL,
    UpdatedAtUtc    datetime2(0) NOT NULL DEFAULT SYSUTCDATETIME()
);

IF OBJECT_ID(N'dbo.ErrorLog', N'U') IS NULL
CREATE TABLE dbo.ErrorLog (
    ErrorLogId      bigint IDENTITY(1,1) NOT NULL PRIMARY KEY,
    LoggedAtUtc     datetime2(0) NOT NULL DEFAULT SYSUTCDATETIME(),
    FileHash        binary(32) NULL,
    SourcePath      nvarchar(2048) NULL,
    SourceRowNumber int NULL,
    CustomerId      nvarchar(50) NULL,
    Stage           nvarchar(30) NOT NULL,
    ErrorMessage    nvarchar(4000) NOT NULL
);

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'dbo.ErrorLog', N'U')
      AND name = N'UX_ErrorLog_FileRow'
)
CREATE UNIQUE INDEX UX_ErrorLog_FileRow
    ON dbo.ErrorLog (FileHash, SourceRowNumber)
    WHERE SourceRowNumber IS NOT NULL;

IF OBJECT_ID(N'dbo.CustomerBatch', N'U') IS NULL
CREATE TABLE dbo.CustomerBatch (
    BatchSlot   bit NOT NULL PRIMARY KEY CHECK (BatchSlot = 1),
    FileHash    binary(32) NOT NULL,
    SourcePath  nvarchar(2048) NOT NULL,
    [RowCount]    int NOT NULL
);

IF OBJECT_ID(N'dbo.CustomerInput', N'U') IS NULL
CREATE TABLE dbo.CustomerInput (
    SourceRowNumber int NOT NULL PRIMARY KEY,
    RawCustomerId   nvarchar(50) NOT NULL,
    CustomerName    nvarchar(200) NULL,
    RawEmail        nvarchar(254) NOT NULL,
    JoinDate        date NULL,
    LoyaltyPoints   int NULL,
    Region          nvarchar(20) NOT NULL,
    ValidationError nvarchar(500) NOT NULL
);

-- Stage rows can be appended twice if the Data Flow restarts after a partial load.
-- Publication checks and collapses repeats by source row number.
IF OBJECT_ID(N'dbo.CustomerValid', N'U') IS NULL
CREATE TABLE dbo.CustomerValid (
    SourceRowNumber      int NOT NULL,
    NormalizedCustomerId nvarchar(50) COLLATE Latin1_General_100_BIN2 NOT NULL,
    NormalizedEmail      nvarchar(254) NOT NULL
);
IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'dbo.CustomerValid', N'U')
      AND name = N'IX_CustomerValid_Row'
)
CREATE INDEX IX_CustomerValid_Row ON dbo.CustomerValid (SourceRowNumber);

IF OBJECT_ID(N'dbo.CustomerRejected', N'U') IS NULL
CREATE TABLE dbo.CustomerRejected (
    SourceRowNumber int NOT NULL,
    ValidationError nvarchar(500) NOT NULL
);
IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'dbo.CustomerRejected', N'U')
      AND name = N'IX_CustomerRejected_Row'
)
CREATE INDEX IX_CustomerRejected_Row ON dbo.CustomerRejected (SourceRowNumber);
GO

CREATE OR ALTER PROCEDURE dbo.StageCustomerJson
    @JsonPath nvarchar(2048)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Json nvarchar(max), @FileHash binary(32), @Rows int;
    BEGIN TRY
        IF NULLIF(TRIM(@JsonPath), N'') IS NULL
            THROW 51001, 'Provide the full path to the UTF-8 JSON file.', 1;

        -- BULK requires a literal path. Escape embedded quotes, and parameterize the output.
        DECLARE @Sql nvarchar(max) =
            N'SELECT @Payload = CONVERT(nvarchar(max), BulkColumn)' +
            N' FROM OPENROWSET(BULK ''' + REPLACE(CONVERT(nvarchar(max), @JsonPath), N'''', N'''''') +
            N''', SINGLE_CLOB, CODEPAGE = ''65001'') AS input_file;';
        EXEC sys.sp_executesql @Sql, N'@Payload nvarchar(max) OUTPUT', @Payload=@Json OUTPUT;

        IF LEFT(@Json, 1) = NCHAR(65279)
            SET @Json = STUFF(@Json, 1, 1, N'');
        IF COALESCE(ISJSON(@Json, ARRAY), 0) <> 1
            THROW 51002, 'The input must contain a valid JSON array.', 1;
        SET @FileHash = HASHBYTES('SHA2_256', @Json);

        BEGIN TRANSACTION;
        TRUNCATE TABLE dbo.CustomerValid;
        TRUNCATE TABLE dbo.CustomerRejected;
        TRUNCATE TABLE dbo.CustomerInput;
        DELETE FROM dbo.CustomerBatch;

        WITH raw AS (
            SELECT CONVERT(int, element.[key]) + 1 AS SourceRowNumber,
                   element.[type] AS JsonType,
                   TRIM(fields.CustomerId) AS CustomerId,
                   TRIM(fields.CustomerName) AS CustomerName,
                   NULLIF(TRIM(fields.Email), N'') AS Email,
                   TRIM(fields.JoinDate) AS JoinDateText,
                   TRIM(fields.LoyaltyPoints) AS PointsText,
                   UPPER(TRIM(fields.Region)) AS RegionText
            FROM OPENJSON(@Json) AS element
            OUTER APPLY OPENJSON(CASE WHEN element.[type] = 5 THEN element.[value] ELSE N'{}' END)
                WITH (
                    CustomerId    nvarchar(max) '$.customer_id',
                    CustomerName  nvarchar(max) '$.customer_name',
                    Email         nvarchar(max) '$.email',
                    JoinDate      nvarchar(max) '$.join_date',
                    LoyaltyPoints nvarchar(max) '$.loyalty_points',
                    Region        nvarchar(max) '$.region'
                ) AS fields
        ),
        typed AS (
            SELECT raw.*,
                   CASE
                     WHEN LEN(JoinDateText) = 10 AND JoinDateText LIKE N'[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
                        THEN TRY_CONVERT(date, CONVERT(nvarchar(10), JoinDateText), 23)
                     WHEN LEN(JoinDateText) = 10 AND JoinDateText LIKE N'[0-9][0-9][0-9][0-9]/[0-9][0-9]/[0-9][0-9]'
                        THEN TRY_CONVERT(date, CONVERT(nvarchar(10), JoinDateText), 111)
                     WHEN LEN(JoinDateText) = 20 AND JoinDateText COLLATE Latin1_General_100_BIN2
                          LIKE N'[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z'
                        THEN CONVERT(date, TRY_CONVERT(datetime2(0), CONVERT(nvarchar(19), LEFT(JoinDateText, 19)), 126))
                   END AS CleanJoinDate,
                   CASE
                     WHEN PointsText IS NULL THEN 0
                     WHEN LEN(PointsText) BETWEEN 1 AND 10
                          AND PointsText COLLATE Latin1_General_100_BIN2 NOT LIKE N'%[^0-9]%'
                        THEN TRY_CONVERT(int, CONVERT(nvarchar(10), PointsText))
                   END AS Points
            FROM raw
        ),
        checked AS (
            SELECT typed.*,
                   CASE
                     WHEN JsonType <> 5 THEN N'NOT_AN_OBJECT'
                     ELSE CONCAT_WS(N'; ',
                       CASE WHEN CustomerId IS NULL OR DATALENGTH(CustomerId) NOT BETWEEN 2 AND 100 OR
                           UPPER(CustomerId) COLLATE Latin1_General_100_BIN2 LIKE N'%[^A-Z0-9]%'
                           THEN N'INVALID_CUSTOMER_ID' END,
                       CASE WHEN CustomerName IS NULL OR DATALENGTH(CustomerName) NOT BETWEEN 2 AND 400
                           THEN N'INVALID_CUSTOMER_NAME' END,
                       CASE WHEN Email IS NOT NULL AND (
                           DATALENGTH(Email) > 508 OR Email NOT LIKE N'%_@_%._%' OR
                           LEN(Email) - LEN(REPLACE(Email, N'@', N'')) <> 1 OR
                           CHARINDEX(N' ', Email) > 0 OR CHARINDEX(NCHAR(9), Email) > 0 OR
                           CHARINDEX(NCHAR(10), Email) > 0 OR CHARINDEX(NCHAR(13), Email) > 0
                       ) THEN N'INVALID_EMAIL' END,
                       CASE WHEN CleanJoinDate IS NULL THEN N'INVALID_JOIN_DATE' END,
                       CASE WHEN Points IS NULL THEN N'INVALID_LOYALTY_POINTS' END,
                       CASE WHEN COALESCE(NULLIF(RegionText,N''),N'UNKNOWN')
                                     NOT IN (N'NORTH',N'SOUTH',N'EAST',N'WEST',N'UNKNOWN')
                           THEN N'INVALID_REGION' END
                     )
                   END AS Errors
            FROM typed
        ),
        ranked AS (
            SELECT checked.*,
                   ROW_NUMBER() OVER (
                     PARTITION BY UPPER(CONVERT(nvarchar(50), CustomerId)) COLLATE Latin1_General_100_BIN2
                     ORDER BY CASE WHEN Errors = N'' THEN 0 ELSE 1 END, SourceRowNumber
                   ) AS CustomerRank
            FROM checked
        )
        INSERT dbo.CustomerInput
               (SourceRowNumber, RawCustomerId, CustomerName, RawEmail, JoinDate, LoyaltyPoints, Region, ValidationError)
        SELECT SourceRowNumber,
               COALESCE(CONVERT(nvarchar(50), CustomerId),N''),
               CONVERT(nvarchar(200), CustomerName),
               COALESCE(CONVERT(nvarchar(254), Email),N''),
               CleanJoinDate,
               Points,
               CASE RegionText
                   WHEN N'NORTH' THEN N'North' WHEN N'SOUTH' THEN N'South'
                   WHEN N'EAST' THEN N'East' WHEN N'WEST' THEN N'West'
                   ELSE N'Unknown'
               END,
               CASE WHEN Errors = N'' AND CustomerRank > 1 THEN N'DUPLICATE_CUSTOMER_ID'
                    ELSE Errors END
        FROM ranked;

        SET @Rows = @@ROWCOUNT;
        INSERT dbo.CustomerBatch (BatchSlot, FileHash, SourcePath, [RowCount])
        VALUES (1, @FileHash, @JsonPath, @Rows);
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        INSERT dbo.ErrorLog (FileHash, SourcePath, Stage, ErrorMessage)
        VALUES (@FileHash, @JsonPath, N'Extract', ERROR_MESSAGE());
        THROW;
    END CATCH;
END;
GO

CREATE OR ALTER PROCEDURE dbo.PublishCustomerBatch
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @FileHash binary(32), @SourcePath nvarchar(2048), @Rows int;
    BEGIN TRY
        BEGIN TRANSACTION;
        SELECT @FileHash = FileHash, @SourcePath = SourcePath, @Rows = [RowCount]
        FROM dbo.CustomerBatch WHERE BatchSlot = 1;

        IF @FileHash IS NULL
            THROW 51003, 'No staged JSON batch is available.', 1;
        IF @Rows <> (SELECT COUNT(*) FROM dbo.CustomerInput)
          OR EXISTS (
            SELECT 1
            FROM dbo.CustomerInput AS i
            WHERE (i.ValidationError = N'' AND NOT EXISTS (
                        SELECT 1 FROM dbo.CustomerValid AS v WHERE v.SourceRowNumber = i.SourceRowNumber))
               OR (i.ValidationError <> N'' AND NOT EXISTS (
                        SELECT 1 FROM dbo.CustomerRejected AS r WHERE r.SourceRowNumber = i.SourceRowNumber))
          )
          OR EXISTS (
            SELECT 1 FROM dbo.CustomerValid AS v
            LEFT JOIN dbo.CustomerInput AS i ON i.SourceRowNumber = v.SourceRowNumber
            WHERE i.SourceRowNumber IS NULL OR i.ValidationError <> N''
          )
          OR EXISTS (
            SELECT 1 FROM dbo.CustomerRejected AS r
            LEFT JOIN dbo.CustomerInput AS i ON i.SourceRowNumber = r.SourceRowNumber
            WHERE i.SourceRowNumber IS NULL OR i.ValidationError = N'' OR r.ValidationError <> i.ValidationError
          )
            THROW 51004, 'Staged rows do not reconcile with the Data Flow outputs.', 1;

        SELECT DISTINCT v.NormalizedCustomerId AS CustomerId, i.CustomerName,
               NULLIF(v.NormalizedEmail, N'') AS Email, i.JoinDate, i.LoyaltyPoints, i.Region
        INTO #Accepted
        FROM dbo.CustomerValid AS v
        JOIN dbo.CustomerInput AS i ON i.SourceRowNumber = v.SourceRowNumber;
        CREATE UNIQUE CLUSTERED INDEX IX_Accepted_Id ON #Accepted (CustomerId);

        UPDATE target SET CustomerName = src.CustomerName, Email = src.Email, JoinDate = src.JoinDate,
            LoyaltyPoints = src.LoyaltyPoints, Region = src.Region, UpdatedAtUtc = SYSUTCDATETIME()
        FROM dbo.Customers AS target
        JOIN #Accepted AS src ON src.CustomerId = target.CustomerId
        WHERE EXISTS (
            SELECT src.CustomerName, src.Email, src.JoinDate, src.LoyaltyPoints, src.Region
            EXCEPT
            SELECT target.CustomerName, target.Email, target.JoinDate, target.LoyaltyPoints, target.Region
        );

        INSERT dbo.Customers (CustomerId, CustomerName, Email, JoinDate, LoyaltyPoints, Region)
        SELECT src.CustomerId, src.CustomerName, src.Email, src.JoinDate, src.LoyaltyPoints, src.Region
        FROM #Accepted AS src
        WHERE NOT EXISTS (SELECT 1 FROM dbo.Customers AS target WHERE target.CustomerId = src.CustomerId);

        INSERT dbo.ErrorLog (FileHash, SourcePath, SourceRowNumber, CustomerId, Stage, ErrorMessage)
        SELECT DISTINCT @FileHash, @SourcePath, input.SourceRowNumber,
               NULLIF(input.RawCustomerId,N''), N'Validation', rejected.ValidationError
        FROM dbo.CustomerRejected AS rejected
        JOIN dbo.CustomerInput AS input ON input.SourceRowNumber = rejected.SourceRowNumber
        WHERE NOT EXISTS (
            SELECT 1 FROM dbo.ErrorLog AS saved
            WHERE saved.FileHash = @FileHash AND saved.SourceRowNumber = input.SourceRowNumber
        );
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        INSERT dbo.ErrorLog (FileHash, SourcePath, Stage, ErrorMessage)
        VALUES (@FileHash, @SourcePath, N'Publish', ERROR_MESSAGE());
        THROW;
    END CATCH;
END;
GO
