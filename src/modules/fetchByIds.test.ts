import { describe, it, expect, vi, type Mock } from 'vitest'

import { fetchByIds } from './fetchByIds'
import { apiFetch } from './api'

vi.mock('./api', () => ({
  apiFetch: vi.fn(),
}))

const apiFetchMock: Mock = vi.mocked(apiFetch)

// what postgrest answers: the { id } row of every id in the url
const answerRequestedRows = () =>
  apiFetchMock.mockImplementation(async (url: string) => {
    const ids = url.match(/id=in\.\((.*)\)$/)?.[1].split(',') ?? []
    return ids.map((id) => ({ id }))
  })
const requestedUrls = () => apiFetchMock.mock.calls.map((call) => call[0])

// uuid-shaped ids, so the urls have the length of real ones
const uuid = (n: number) =>
  `c3d16b16-1c13-11ea-8282-${String(n).padStart(12, '0')}`

describe('fetchByIds', () => {
  it('asks for few ids in one request', async () => {
    answerRequestedRows()
    const ids = [uuid(1), uuid(2)]

    const rows = await fetchByIds({ path: '/object', ids })

    expect(requestedUrls()).toEqual([
      `/object?select=id&id=in.(${ids.join(',')})`,
    ])
    expect(rows).toEqual(ids.map((id) => ({ id })))
  })

  it('asks for the ids of a big import in chunks that fit one request each', async () => {
    answerRequestedRows()
    // the Artwert import of 2026-12-25: every id counted as not existing
    const ids = Array.from({ length: 1972 }, (_, n) => uuid(n))

    const rows = await fetchByIds({ path: '/object', ids })

    expect(apiFetch).toHaveBeenCalledTimes(20)
    requestedUrls().forEach((url) => expect(url.length).toBeLessThan(4000))
    // nothing lost, nothing twice, in the order asked for
    expect(rows.map((row) => row.id)).toEqual(ids)
  })

  it('takes a chunk size of its own', async () => {
    answerRequestedRows()

    await fetchByIds({
      path: '/object',
      ids: [uuid(1), uuid(2), uuid(3)],
      chunkSize: 2,
    })

    expect(requestedUrls()).toHaveLength(2)
    expect(requestedUrls()[1]).toMatch(new RegExp(`${uuid(3)}\\)$`))
  })

  it('asks for nothing without ids', async () => {
    answerRequestedRows()

    const rows = await fetchByIds({ path: '/object', ids: [] })

    expect(apiFetch).not.toHaveBeenCalled()
    expect(rows).toEqual([])
  })

  it('stops at a failing chunk and passes the error on', async () => {
    apiFetchMock
      .mockResolvedValueOnce([{ id: uuid(1) }])
      .mockRejectedValueOnce(new Error('431 Request Header Fields Too Large'))

    await expect(
      fetchByIds({
        path: '/object',
        ids: [uuid(1), uuid(2), uuid(3)],
        chunkSize: 1,
      }),
    ).rejects.toThrow('431')
    expect(apiFetch).toHaveBeenCalledTimes(2)
  })
})
