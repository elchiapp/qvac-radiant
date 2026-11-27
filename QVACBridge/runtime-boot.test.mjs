import test from 'node:test'
import assert from 'node:assert/strict'
import fs from 'node:fs'
import path from 'node:path'
import os from 'node:os'
import { spawn } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import crypto from 'node:crypto'
import { execFile } from 'node:child_process'
import { promisify } from 'node:util'

test('Bare cache verification advances explicit file offsets and reaches EOF', { timeout: 5000 }, async t => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'radiant-bare-checksum-'))
  t.after(() => fs.rmSync(root, { recursive: true, force: true }))
  const cwd = path.dirname(fileURLToPath(import.meta.url))
  const bytes = Buffer.alloc(3 * 1024 * 1024 + 17, 23)
  const file = path.join(root, 'synthetic.bin')
  fs.writeFileSync(file, bytes)
  const source = { name: 'Synthetic multi-chunk model', src: 'https://example.test/synthetic.bin', expectedSize: bytes.length,
    sha256Checksum: crypto.createHash('sha256').update(bytes).digest('hex') }
  const code = `import fs from 'bare-fs';import path from 'bare-path';import crypto from 'bare-crypto';import {Buffer} from 'bare-buffer';import {SelectedAssets} from './selected-assets.mjs';const policy=new SelectedAssets({fs,path,crypto,Buffer,root:${JSON.stringify(root)},download:()=>{throw Error('Unexpected download')}});console.log('VERIFIED='+await policy.require(${JSON.stringify(source)}));`
  const result = await promisify(execFile)(path.join(cwd, 'node_modules/bare-runtime-darwin-arm64/bin/bare'), ['-e', code], { cwd, timeout: 2000 })
  assert.match(result.stdout, /VERIFIED=/)
})

test('the actual selected QVAC plugin assembly starts without a model download', { timeout: 20000 }, async t => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'radiant-sdk-boot-'))
  t.after(() => fs.rmSync(root, { recursive: true, force: true }))
  const cwd = path.dirname(fileURLToPath(import.meta.url))
  const config = path.join(root, 'qvac.config.json')
  fs.writeFileSync(config, JSON.stringify({ cacheDirectory: path.join(root, 'Models'), loggerConsoleOutput: false }))
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !/TOKEN|PASSWORD|SECRET|^OP_|^DROPSIFT_|^QVAC_|^SNAP_USER_COMMON$/.test(key)))
  const child = spawn(path.join(cwd, 'node_modules/bare-runtime-darwin-arm64/bin/bare'), ['bootstrap.cjs'], {
    cwd, env: { ...env, QVAC_CONFIG_PATH: config, DROPSIFT_QVAC_MODEL_ROOT: path.join(root, 'Models'), SNAP_USER_COMMON: path.join(root, 'registry') },
    stdio: ['pipe', 'pipe', 'pipe']
  })
  t.after(() => child.kill())
  let stdout = '', stderr = ''
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(Error('SDK boot timed out: ' + stderr)), 15000)
    const done = error => { clearTimeout(timer); error ? reject(error) : resolve() }
    child.on('error', done)
    child.on('exit', code => { if (!stdout.includes('"id":"boot"')) done(Error('SDK exited ' + code + ': ' + stderr)) })
    child.stderr.on('data', data => { stderr += data })
    child.stdout.on('data', data => {
      stdout += data
      if (stdout.includes('"id":"boot"')) done()
    })
    child.stdin.write(JSON.stringify({ id: 'boot', method: 'ping' }) + '\n')
  })
  assert.match(stdout, /QVAC inference 0\.22\.0 ready/)
  assert.equal(stderr.includes('MODULE_NOT_FOUND'), false)
  assert.equal(fs.existsSync(path.join(root, 'Models')) && fs.readdirSync(path.join(root, 'Models')).some(name => name.endsWith('.gguf')), false)
})
