import { apiFetch } from './api'

// Rows ({ id }) of a table for the given ids - the existence check of the
// imports. The ids do not fit into one request: the production stack
// refuses a request head (url and headers together) of more than about
// 16 KB (http/2) with 431 Request Header Fields Too Large, before
// postgrest sees it. 549 uuids in one url were too many, and every id
// counted as not existing. So the ids are asked for in chunks, one
// request after the other, and the answers are joined.
export const fetchByIds = async ({
  path,
  ids,
  chunkSize = 100,
}: {
  path: string
  ids: any[]
  chunkSize?: number
}): Promise<any[]> => {
  const rows: any[] = []
  for (let start = 0; start < ids.length; start += chunkSize) {
    const chunk = ids.slice(start, start + chunkSize)
    rows.push(
      ...(await apiFetch(`${path}?select=id&id=in.(${chunk.join(',')})`)),
    )
  }
  return rows
}
