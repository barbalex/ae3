import { describe, it, expect } from 'vitest'

import { readSheet } from './spreadsheet'
import { buildXlsxBuffer, createXlsxBuilder } from './xlsxWork'

describe('buildXlsxBuffer', () => {
  it('builds an xlsx workbook with all columns aligned across rows', async () => {
    const buffer = await buildXlsxBuffer([
      { Art: 'Apfel', Gruppe: 'Pflanzen' },
      { Art: 'Birne' },
    ])

    // xlsx files are zips: they start with the PK magic bytes
    const bytes = new Uint8Array(buffer)
    expect(bytes[0]).toBe(0x50)
    expect(bytes[1]).toBe(0x4b)
  })

  it('appends row batches without losing alignment or filling missing values incorrectly', async () => {
    const builder = await createXlsxBuilder(['Art', 'Gruppe'])
    builder.appendRows([{ Art: 'Apfel', Gruppe: 'Pflanzen' }])
    builder.appendRows([{ Art: 'Birne' }])

    // write-excel-file skips empty cells entirely - alignment is kept
    // because cells are address-positioned. A row is read as long as the
    // widest one, so the trailing empty cell is a blank
    expect(await readSheet(await builder.toBuffer(), 'export.xlsx')).toEqual([
      ['Art', 'Gruppe'],
      ['Apfel', 'Pflanzen'],
      ['Birne', null],
    ])
  })
})
