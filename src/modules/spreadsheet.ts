/**
 * The app's spreadsheet reading: the first sheet of a file as rows. Every
 * import goes through here, so the library behind it is exchanged in one
 * place.
 *
 * The library (hucre) is loaded on demand, by name — so that the bundler
 * leaves the rest of it out of the chunk — and only once a file is actually
 * read. It is loaded in the import worker only (workers/
 * xlsxImport.worker.ts); its chunk, assets/hucre-*.js, is kept out of the
 * precache (vite.config.ts).
 *
 * A date is the text of the day and the time the file shows: a day as
 * 2024-01-10, a day with a time as 2024-01-10T12:00. That is what an import
 * stores, and it reads the same in every time zone.
 *
 * Files: xlsx, xls and ods; csv is read the way a spreadsheet shows it
 * (numbers, yes/no and dates typed).
 */

/** A cell as the app reads it: what a spreadsheet shows for it. A blank cell is null. */
export type CellValue = string | number | boolean | null

type Sheet = Awaited<
  ReturnType<(typeof import('hucre'))['read']>
>['sheets'][number]

// what Excel shows for a cell whose formula failed: no value, to the app
const errors = new Set([
  '#NULL!',
  '#DIV/0!',
  '#VALUE!',
  '#REF!',
  '#NAME?',
  '#NUM!',
  '#N/A',
  '#GETTING_DATA',
])

const extension = (fileName: string) =>
  fileName.split('.').pop()?.toLowerCase() ?? ''

// a zip (xlsx, ods) or an OLE2 container (xls) — the whole magic number, so
// that a text beginning with the letters PK stays a text
const isFile = (bytes: Uint8Array) =>
  (bytes[0] === 0x50 &&
    bytes[1] === 0x4b &&
    (bytes[2] === 0x03 || bytes[2] === 0x05 || bytes[2] === 0x07)) ||
  (bytes[0] === 0xd0 &&
    bytes[1] === 0xcf &&
    bytes[2] === 0x11 &&
    bytes[3] === 0xe0)

const isBlank = (row: readonly unknown[]) =>
  row.every((cell) => cell === null || cell === undefined || cell === '')

// rows as long as the widest one: a row of an ods ends at its last value
const withWidth = (rows: CellValue[][]) => {
  const width = rows.reduce((width, row) => Math.max(width, row.length), 0)
  return rows.map((row) => [
    ...row,
    ...Array<null>(width - row.length).fill(null),
  ])
}

const pad = (number: number, width = 2) => String(number).padStart(width, '0')

/** the library reads a date as the day and the time the file shows, in UTC */
const dateText = (date: Date): string => {
  const day = `${pad(date.getUTCFullYear(), 4)}-${pad(date.getUTCMonth() + 1)}-${pad(date.getUTCDate())}`
  const time = `${pad(date.getUTCHours())}:${pad(date.getUTCMinutes())}`
  const seconds = date.getUTCSeconds() + date.getUTCMilliseconds()
  if (time === '00:00' && seconds === 0) return day
  return seconds ? `${day}T${time}:${pad(date.getUTCSeconds())}` : `${day}T${time}`
}

/** the first sheet of a binary file, as the library read it */
const readFirstSheet = async (
  bytes: Uint8Array,
  fileName: string,
): Promise<Sheet | undefined> => {
  const { read, readOds } = await import('hucre')
  // read() knows an ods by a first entry named mimetype, which not every
  // writer puts there
  const workbook =
    extension(fileName) === 'ods' ?
      await readOds(bytes, { sheets: [0] })
    : await read(bytes, { sheets: [0] })
  return workbook.sheets[0]
}

/**
 * The first sheet of a file as rows of values, blank rows left out. A blank
 * cell is null: empty, a failed formula, a formula without a result.
 */
export const readSheet = async (
  data: ArrayBuffer | Uint8Array,
  fileName: string,
): Promise<CellValue[][]> => {
  const bytes = new Uint8Array(data)
  if (!isFile(bytes)) {
    const { parseCsv } = await import('hucre')
    // typed as a spreadsheet shows a text, as it always was: 1001 a number,
    // TRUE yes, 2024-01-10 a day — and 007 the number 7
    const cells = parseCsv(bytes, {
      typeInference: true,
      preserveLeadingZeros: false,
    })
    return withWidth(
      cells
        .filter((row) => !isBlank(row))
        .map((row) =>
          row.map((value) =>
            value === undefined || value === '' ?
              null
            : value instanceof Date ? dateText(value)
            : value,
          ),
        ),
    )
  }
  const sheet = await readFirstSheet(bytes, fileName)
  // xlsx tells a failed formula apart from text; the other formats hand its
  // error over as text
  const typed = sheet?.cells
  return withWidth(
    (sheet?.rows ?? [])
      .map((row, r) =>
        row.map((value, c) => {
          if (
            value === '' ||
            value === null ||
            typed?.get(`${r},${c}`)?.type === 'error'
          )
            return null
          if (typeof value === 'string') return errors.has(value) ? null : value
          return value instanceof Date ? dateText(value) : value
        }),
      )
      .filter((row) => !isBlank(row)),
  )
}

/**
 * Rows of values as objects, keyed by the first row — named as the import's
 * checks expect: a column that repeats gets a number (Art, Art_1), one
 * without a name is __EMPTY, __EMPTY_1. A blank cell is left out.
 */
export const sheetToObjects = (
  rows: CellValue[][],
): Record<string, unknown>[] => {
  const seen = new Map<string, number>()
  const names = (rows[0] ?? []).map((header) => {
    const name = header === null ? '__EMPTY' : String(header)
    const count = seen.get(name) ?? 0
    seen.set(name, count + 1)
    return count ? `${name}_${count}` : name
  })
  return rows.slice(1).map((row) => {
    const object: Record<string, unknown> = {}
    names.forEach((name, column) => {
      const value = row[column]
      if (value === null || value === undefined) return
      // a column named __proto__ is a property here, not the prototype
      Object.defineProperty(object, name, {
        value,
        enumerable: true,
        writable: true,
        configurable: true,
      })
    })
    return object
  })
}
