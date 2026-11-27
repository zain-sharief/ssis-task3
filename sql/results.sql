-- Run this in the same database after package execution. No names or emails are shown.
SELECT b.[RowCount] AS SourceRows,
       (SELECT COUNT(DISTINCT SourceRowNumber) FROM dbo.CustomerValid) AS Accepted,
       (SELECT COUNT(DISTINCT SourceRowNumber) FROM dbo.CustomerRejected) AS Rejected,
       (SELECT COUNT(*) FROM dbo.Customers) AS TotalCustomerRows,
       (SELECT COUNT(*) FROM dbo.ErrorLog WHERE FileHash = b.FileHash AND Stage = N'Validation') AS ValidationErrorsForFile
FROM dbo.CustomerBatch AS b;

SELECT Region, COUNT(*) AS Customers
FROM dbo.Customers
GROUP BY Region
ORDER BY Region;

SELECT TRIM(reason.[value]) AS Reason, COUNT(*) AS Occurrences
FROM dbo.ErrorLog AS errors
JOIN dbo.CustomerBatch AS b ON b.FileHash = errors.FileHash
CROSS APPLY STRING_SPLIT(errors.ErrorMessage, N';') AS reason
WHERE errors.Stage = N'Validation'
GROUP BY TRIM(reason.[value])
ORDER BY Occurrences DESC, Reason;
