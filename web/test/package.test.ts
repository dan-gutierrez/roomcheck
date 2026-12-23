// Checks that package.json points at files that exist after `npm run build`.
// The build checks are skipped until web/dist has been built.

import { existsSync, readFileSync } from 'node:fs'
import { dirname, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { describe, expect, it } from 'vitest'

const webDir = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const pkg = JSON.parse(readFileSync(resolve(webDir, 'package.json'), 'utf8')) as {
  main: string
  module: string
  types: string
  exports: Record<string, string | { types?: string; import?: string; default?: string }>
  files: string[]
}
const built = existsSync(resolve(webDir, 'dist'))

function exportPaths(value: string | { types?: string; import?: string; default?: string }): string[] {
  if (typeof value === 'string') return [value]
  return Object.values(value).filter((v): v is string => typeof v === 'string')
}

function packagePaths(): string[] {
  const paths = [pkg.main, pkg.module, pkg.types]
  for (const entry of Object.values(pkg.exports)) paths.push(...exportPaths(entry))
  return paths
}

describe('package.json paths', () => {
  it('declares main, module, types and exports', () => {
    expect(typeof pkg.main).toBe('string')
    expect(typeof pkg.module).toBe('string')
    expect(typeof pkg.types).toBe('string')
    expect(pkg.exports['.']).toBeDefined()
  })

  it.skipIf(!built)('points main, module, types and exports at built files', () => {
    for (const rel of packagePaths()) {
      expect(rel.startsWith('./'), `${rel} is relative`).toBe(true)
      expect(existsSync(resolve(webDir, rel)), `${rel} exists after build`).toBe(true)
    }
  })

  it.skipIf(!built)('lists only files that exist in the package folder', () => {
    for (const rel of pkg.files) expect(existsSync(resolve(webDir, rel)), `${rel} exists`).toBe(true)
  })

  it.skipIf(!built)('built module is working JavaScript with the public API', async () => {
    const mod = (await import(pathToFileURL(resolve(webDir, pkg.module)).href)) as Record<string, unknown>
    for (const name of ['createSequence', 'analyze', 'renderChannels', 'distancesM', 'subArrival']) {
      expect(typeof mod[name], name).toBe('function')
    }
    expect(typeof mod.FIVE_ONE, 'FIVE_ONE').toBe('object')
    const types = readFileSync(resolve(webDir, pkg.types), 'utf8')
    expect(types).toContain('analyze')
    expect(types).toContain('createSequence')
  })
})
