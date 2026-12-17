import { readSheet, sheetToObjects } from './spreadsheet'

/**
 * parses an xlsx/xls/csv/ods file into rows. Runs inside
 * workers/xlsxImport.worker.ts - the spreadsheet library is loaded only
 * there (see spreadsheet.ts for the actual reading)
 */
export const parseXlsx = async ({
  data,
  fileName,
}: {
  data: ArrayBuffer
  fileName: string
}): Promise<any[]> => sheetToObjects(await readSheet(data, fileName))
