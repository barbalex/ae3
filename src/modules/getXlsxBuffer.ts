import { runInWorker } from './runInWorker'

const createWorker = () =>
  new Worker(new URL('../workers/xlsxExport.worker.ts', import.meta.url), {
    type: 'module',
  })

/**
 * writes a dataArray to an Excel workbook - off the main thread, so
 * big exports cannot freeze the ui. The spreadsheet writer
 * (write-excel-file) is loaded inside the worker only (see xlsxWork.ts
 * for the actual work)
 */
export const getXlsxBuffer = (jsonArray: any[]): Promise<any> =>
  runInWorker({ createWorker, payload: jsonArray })
