import { test, expect } from '@playwright/test'
import { existsSync, readdirSync, statSync } from 'node:fs'
import { spawn } from 'node:child_process'

// guards the vite-plugin-pwa config in vite.config.ts: the hucre chunk (the
// spreadsheet reader of the import) must not be precached (it is lazily
// imported on first import) but runtime-cache after first use, so repeated
// offline imports keep working.
// serves the built app itself on its own port, separate from the
// dev server the other specs use
const port = 4199
const base = `http://localhost:${port}`
let previewProc: ReturnType<typeof spawn> | null = null

const responding = async () => {
  try {
    return (await fetch(base, { signal: AbortSignal.timeout(1000) })).ok
  } catch {
    return false
  }
}

test.beforeAll(async () => {
  // rebuild when there is no build or the pwa config changed after it
  if (
    !existsSync('dist/sw.js') ||
    statSync('vite.config.ts').mtimeMs > statSync('dist/sw.js').mtimeMs
  ) {
    await new Promise<void>((resolve, reject) => {
      const build = spawn('npm', ['run', 'build'], { stdio: 'ignore' })
      build.on('exit', (code) =>
        code === 0 ? resolve() : reject(new Error('npm run build failed')),
      )
    })
  }
  if (await responding()) return
  previewProc = spawn(
    'npx',
    ['vite', 'preview', '--port', String(port), '--strictPort'],
    { stdio: 'ignore', detached: true },
  )
  for (let i = 0; i < 100; i++) {
    if (await responding()) return
    await new Promise((r) => setTimeout(r, 100))
  }
  throw new Error('vite preview did not come up')
})

test.afterAll(async () => {
  if (previewProc) {
    try {
      process.kill(-previewProc.pid!)
    } catch {
      // already gone
    }
  }
})

test('the spreadsheet chunk of the import is not precached but runtime-cache on first fetch', async ({
  browser,
}) => {
  const ctx = await browser.newContext({ baseURL: base })
  const page = await ctx.newPage()
  const errors: string[] = []
  page.on('pageerror', (e) => errors.push(e.message))

  await page.goto('/')
  await page.evaluate(async () => {
    await navigator.serviceWorker.ready
  })
  await page.reload()
  await page.waitForFunction(() => navigator.serviceWorker.controller !== null)

  // the precache must not contain the spreadsheet library
  const precacheUrls = await page.evaluate(async () => {
    const names = await caches.keys()
    const precache = names.find((n) => n.includes('precache'))
    const cache = await caches.open(precache!)
    return (await cache.keys()).map((r) => r.url)
  })
  const readerChunks = readdirSync('dist/assets').filter((f) =>
    /^hucre-.*\.js$/.test(f),
  )
  // the library is lazily imported, so its chunk must exist
  expect(readerChunks.length).toBeGreaterThan(0)
  expect(
    precacheUrls.filter((u) => readerChunks.some((c) => u.includes(c))),
  ).toEqual([])

  // fetching it through the service worker returns 200 and populates the
  // runtime cache (workbox writes the entry asynchronously)
  for (const chunk of readerChunks) {
    const status = await page.evaluate(
      async (c) => (await fetch(`assets/${c}`)).status,
      chunk,
    )
    expect(status).toBe(200)
  }
  const runtimeUrls = await page.evaluate(async (chunks) => {
    const wanted = chunks.map((c) => new URL(`assets/${c}`, location.origin).href)
    for (let i = 0; i < 50; i++) {
      const cache = await caches.open('excel-chunks')
      const keys = (await cache.keys()).map((r) => r.url)
      if (wanted.every((u) => keys.includes(u))) return keys
      await new Promise((r) => setTimeout(r, 100))
    }
    const cache = await caches.open('excel-chunks')
    return (await cache.keys()).map((r) => r.url)
  }, readerChunks)
  for (const chunk of readerChunks) {
    expect(runtimeUrls).toContain(`${base}/assets/${chunk}`)
  }

  expect(errors).toEqual([])
})
