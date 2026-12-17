import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { describe, expect, it } from 'vitest'

import { validateImportData } from '../components/PropertyCollection/validateImportData'
import { parseXlsx } from './xlsxImportWork'
import { readSheet, sheetToObjects } from './spreadsheet'

// The fixtures were written once, each by another writer than the reader
// where there was one: cells.xlsx and cells.xls with SheetJS 0.20.3 (which
// hucre does not write); cells.ods with hucre, whose ods writer makes no
// error cell. 45301 is 2024-01-10, .5 is noon.
const fixture = (name: string) =>
  new Uint8Array(
    readFileSync(
      join(import.meta.dirname, '../test/fixtures/spreadsheet', name),
    ),
  )
const bytes = (text: string) => new TextEncoder().encode(text)
const utf16le = (text: string) =>
  new Uint8Array(
    [...text].flatMap((character) => {
      const code = character.charCodeAt(0)
      return [code & 255, code >> 8]
    }),
  )
// as the worker gets it: the buffer on its own, and the file's name
const parse = async (name: string, content: string | Uint8Array) => {
  const data = typeof content === 'string' ? bytes(content) : content
  return parseXlsx({
    data: data.buffer.slice(
      data.byteOffset,
      data.byteOffset + data.byteLength,
    ) as ArrayBuffer,
    fileName: name,
  })
}

describe('readSheet', () => {
  it('reads the first sheet of a binary file, a date as the text of its day', async () => {
    const rows = [
      ['Art', 'Datum', 'Zahl', 'Wahr', null, 'Art', 'Leer', 'Formel', 'Fehler'],
      ['Ände"', '2024-01-10', 2025, true, 'ohne Name', 'zweite', null, 2, null],
      ['Larus', null, -7, false, null, null, null, null, null],
      ['Dritter', '2024-01-10T12:00', 1.5, null, null, null, null, null, null],
      ['007', '2024-01-10', '003', 'TRUE', 12, null, null, null, null],
    ]
    for (const name of ['cells.xlsx', 'cells.xls', 'cells.ods']) {
      // the second sheet is not read, rows are as long as the widest one,
      // the blank row is left out
      expect(await readSheet(fixture(name), name), name).toEqual(rows)
    }
    expect(sheetToObjects(rows)).toEqual([
      {
        Art: 'Ände"',
        Datum: '2024-01-10',
        Zahl: 2025,
        Wahr: true,
        __EMPTY: 'ohne Name',
        Art_1: 'zweite',
        Formel: 2,
      },
      // an empty text, a formula without a result and a failed one: no value
      { Art: 'Larus', Zahl: -7, Wahr: false },
      { Art: 'Dritter', Datum: '2024-01-10T12:00', Zahl: 1.5 },
      {
        Art: '007',
        Datum: '2024-01-10',
        Zahl: '003',
        Wahr: 'TRUE',
        __EMPTY: 12,
      },
    ])
  })

  it('types a text file the way a spreadsheet shows it', async () => {
    // 1001 a number, TRUE yes, 2024-01-10 a day — and 007 the number 7
    expect(
      await parse(
        'werte.csv',
        'Art,Zahl,Code,Wahr,Datum,Halb,Notiz\nA,1001,003,TRUE,2024-01-10,1.5,x\nB,1e3,007,false,"2024-01-10 12:00","1,5",\n\nC,1.10,,true,,,y\nD,,,,10/1/2024,5%,z\n',
      ),
    ).toEqual([
      {
        Art: 'A',
        Zahl: 1001,
        Code: 3,
        Wahr: true,
        Datum: '2024-01-10',
        Halb: 1.5,
        Notiz: 'x',
      },
      {
        Art: 'B',
        Zahl: 1000,
        Code: 7,
        Wahr: false,
        Datum: '2024-01-10 12:00',
        Halb: '1,5',
      },
      { Art: 'C', Zahl: 1.1, Wahr: true, Notiz: 'y' },
      { Art: 'D', Datum: '10/1/2024', Halb: '5%', Notiz: 'z' },
    ])
    // as a Swiss Excel writes it: semicolons. A decimal comma is no
    // thousands separator, so 1,5 stays the text it is
    expect(await parse('de.csv', 'Art;Datum;Halb\nA;10.01.2024;"1,5"\n')).toEqual([
      { Art: 'A', Datum: '10.01.2024', Halb: '1,5' },
    ])
    expect(await parse('werte.tsv', 'Art\tZahl\tCode\nAbies alba\t1001\t003\n')).toEqual([
      { Art: 'Abies alba', Zahl: 1001, Code: 3 },
    ])
    // a byte-order mark is not part of the first name, in UTF-8 and in UTF-16
    expect(
      await parse(
        'bom.csv',
        new Uint8Array([0xef, 0xbb, 0xbf, ...bytes('Art,Zahl\nÄ,1\n')]),
      ),
    ).toEqual([{ Art: 'Ä', Zahl: 1 }])
    expect(
      await parse(
        'utf16.csv',
        new Uint8Array([0xff, 0xfe, ...utf16le('Art,Zahl\r\nÄ,1\r\n')]),
      ),
    ).toEqual([{ Art: 'Ä', Zahl: 1 }])
    // a text beginning with the letters PK is no zip file, whatever its name
    expect(await parse('pk.txt', 'PK,Art\n1,A\n')).toEqual([{ PK: 1, Art: 'A' }])
  })

  it('names the columns as the import checks expect', async () => {
    // a name that repeats gets a number, a column without one is __EMPTY
    expect(sheetToObjects([['a', 'b', 'a', 'b', 'a'], [1, 2, 3, 4, 5]])).toEqual([
      { a: 1, b: 2, a_1: 3, b_1: 4, a_2: 5 },
    ])
    expect(sheetToObjects([[null, 'a', null, null], [1, 2, 3, 4]])).toEqual([
      { __EMPTY: 1, a: 2, __EMPTY_1: 3, __EMPTY_2: 4 },
    ])
    // which is how the import finds data without a key
    const withKeyless = validateImportData(
      await parse('ohne.csv', 'Art,,Zahl\nA,x,1\n'),
    )
    expect(withKeyless.checkState.existsNoDataWithoutKey).toBe(false)
    const clean = validateImportData(await parse('mit.csv', 'Art,Zahl\nA,1\n'))
    expect(clean.checkState.existsNoDataWithoutKey).toBe(true)
    // the first row that is not blank names the columns
    expect(await parse('leer.csv', '\n\nArt,Zahl\nA,1\n')).toEqual([
      { Art: 'A', Zahl: 1 },
    ])
    expect(await parse('nur.csv', 'Art,Zahl\n')).toEqual([])
    // a column named __proto__ is a property, not the prototype
    const [first] = sheetToObjects([['__proto__', 'Art'], ['x', 'A']])
    expect(Object.hasOwn(first, '__proto__')).toBe(true)
    expect(Object.getPrototypeOf(first)).toBe(Object.prototype)
    expect(first.Art).toBe('A')
    expect(({} as Record<string, unknown>).polluted).toBeUndefined()
  })
})
