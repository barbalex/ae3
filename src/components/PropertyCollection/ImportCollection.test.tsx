import { beforeEach, describe, expect, it, vi } from 'vitest'
import { fireEvent, render, screen, waitFor } from '@testing-library/react'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'

import { ImportPco } from './PCO/Import'
import { fetchByIds } from '../../modules/fetchByIds'
import { parseImportFile } from '../../modules/parseImportFile'

// the network and the file reading are mocked: only the dialog's own
// behaviour is under test
vi.mock('../../modules/fetchByIds', () => ({
  fetchByIds: vi.fn(),
}))
vi.mock('../../modules/parseImportFile', () => ({
  parseImportFile: vi.fn(),
}))
vi.mock('../../modules/bulkUpsert', () => ({
  bulkUpsert: vi.fn(),
}))
vi.mock('../shared/DataTable', () => ({
  DataTable: () => <div>preview</div>,
}))

const uuid1 = 'b0f28696-5b59-41cc-ba5a-87f7f1355a1c'
const uuid2 = '0fb5b155-85e2-4bb4-b9d1-e54a2f120a9f'
// the message of a failed existence check (the loading snackbar has
// role="alert" too, so the alert is told by its text)
const failedCheck = () => screen.queryByText(/Existenz-Prüfung fehlgeschlagen/)
// the line of the checklist that tells whether the objectIds exist
const objectLine = () =>
  screen.getByText(/eines Objekts aus\s+arteigenschaften\.ch sein/)
const icon = (name: 'doneIcon' | 'errorIcon') =>
  objectLine().parentElement?.querySelector(`[class*="${name}"]`)
const importButton = () => screen.queryByRole('button', { name: 'importieren' })

// retry: false keeps the other tests quick; the default of the app is 3
const renderDialog = ({ retry = false }: { retry?: number | false } = {}) => {
  const queryClient = new QueryClient({
    defaultOptions: { queries: { retry } },
  })
  render(
    <QueryClientProvider client={queryClient}>
      <ImportPco setImport={() => {}} />
    </QueryClientProvider>,
  )
}

// a dropped file, the way react-dropzone handles one chosen through its input
const dropFile = () =>
  fireEvent.change(document.querySelector('input[type="file"]')!, {
    target: {
      files: [
        new File(['x'], 'arten.xlsx', {
          type: 'application/vnd.openxmlformats-officedocument.spreadsheet.sheet',
        }),
      ],
    },
  })

describe('ImportCollection', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    vi.mocked(parseImportFile).mockResolvedValue([
      { objectId: uuid1, Art: 'Acer campestre' },
      { objectId: uuid2, Art: 'Betula pendula' },
    ])
  })

  it('shows the error of a failed existence check instead of condemning the ids', async () => {
    // what the production stack answered a big file: refused before postgrest
    vi.mocked(fetchByIds).mockRejectedValue(
      Object.assign(new Error('Request Header Fields Too Large'), {
        status: 431,
      }),
    )
    renderDialog()

    dropFile()

    const message = await screen.findByText(/Existenz-Prüfung fehlgeschlagen/)
    expect(message).toHaveTextContent(
      'Existenz-Prüfung fehlgeschlagen: 431 Request Header Fields Too Large',
    )
    expect(message.closest('[role="alert"]')).not.toBeNull()
    expect(message.closest('[role="alert"]')).toHaveTextContent(
      'Die Datei wurde nicht importiert.',
    )
    // the request failed, so nothing is known about the ids: no verdict
    expect(icon('errorIcon')).toBeNull()
    expect(icon('doneIcon')).toBeNull()
    expect(importButton()).not.toBeInTheDocument()
  })

  it('checks again when the file is dropped a second time', async () => {
    vi.mocked(fetchByIds).mockRejectedValue(new Error('Failed to fetch'))
    renderDialog()

    dropFile()
    expect(
      await screen.findByText(/Existenz-Prüfung fehlgeschlagen/),
    ).toHaveTextContent('Existenz-Prüfung fehlgeschlagen: Failed to fetch')

    vi.mocked(fetchByIds).mockResolvedValue([{ id: uuid1 }, { id: uuid2 }])
    dropFile()

    await waitFor(() => expect(icon('doneIcon')).not.toBeNull())
    expect(failedCheck()).not.toBeInTheDocument()
    expect(icon('errorIcon')).toBeNull()
    expect(importButton()).toBeInTheDocument()
    // three lookups per dropped file: objects, relations, collections of origin
    expect(fetchByIds).toHaveBeenCalledTimes(6)
  })

  it('keeps condemning ids that are no object when the check itself worked', async () => {
    vi.mocked(fetchByIds).mockResolvedValue([{ id: uuid1 }])
    renderDialog()

    dropFile()

    await waitFor(() => expect(icon('errorIcon')).not.toBeNull())
    expect(failedCheck()).not.toBeInTheDocument()
    expect(importButton()).not.toBeInTheDocument()
  })

  it('shows a failed check at once - no retries on top of the app default', async () => {
    vi.mocked(fetchByIds).mockRejectedValue(new Error('Failed to fetch'))
    renderDialog({ retry: 3 })

    dropFile()

    // with three retries (1, 2 and 4 seconds apart) the alert would come
    // long after the second this lookup allows
    expect(
      await screen.findByText(/Existenz-Prüfung fehlgeschlagen/),
    ).toHaveTextContent('Existenz-Prüfung fehlgeschlagen: Failed to fetch')
    // one lookup per kind, none repeated
    expect(fetchByIds).toHaveBeenCalledTimes(3)
  })
})
