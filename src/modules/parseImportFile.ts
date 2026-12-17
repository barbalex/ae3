import { runInWorker } from './runInWorker'

const createWorker = () =>
  new Worker(new URL('../workers/xlsxImport.worker.ts', import.meta.url), {
    type: 'module',
  })

/**
 * parses a spreadsheet for the pc/rco imports - off the main thread,
 * so big files cannot freeze the ui. The spreadsheet library is loaded
 * inside the worker only (see spreadsheet.ts for the actual reading). The
 * buffer is transferred, not copied
 */
export const parseImportFile = (
  data: ArrayBuffer,
  fileName: string,
): Promise<any> =>
  runInWorker({
    createWorker,
    payload: { data, fileName },
    transfer: [data],
  })
