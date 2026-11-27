import fs from 'node:fs'
import path from 'node:path'
import os from 'node:os'
import crypto from 'node:crypto'
import test from 'node:test'
import assert from 'node:assert/strict'
import { SelectedAssets, exactLanguageSource } from './selected-assets.mjs'

function fixture (t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'selected-model-assets-'))
  t.after(() => fs.rmSync(root, { recursive: true, force: true }))
  const bytes = Buffer.from('complete synthetic model')
  const source = { name: 'Only selected model', src: 'https://example.test/selected.gguf', expectedSize: bytes.length,
    sha256Checksum: crypto.createHash('sha256').update(bytes).digest('hex') }
  let calls = 0
  const policy = new SelectedAssets({ fs, path, crypto, Buffer, root, download: async selected => {
    calls++; assert.equal(selected, source); fs.writeFileSync(path.join(root, 'selected.gguf'), bytes)
  } })
  return { root, bytes, source, policy, calls: () => calls }
}

test('first onboarding provisions only the explicit selection; subsequent runtime is offline', async t => {
  const f = fixture(t)
  await assert.rejects(f.policy.require(f.source), /MODEL_SETUP_REQUIRED/)
  assert.equal(f.calls(), 0)
  await f.policy.require(f.source, { allowDownloads: true })
  assert.equal(f.calls(), 1)
  await f.policy.require(f.source)
  assert.equal(f.calls(), 1)
})

test('cached startup uses no download API; absent and corrupt files re-gate without fallback', async t => {
  const f = fixture(t)
  const file = path.join(f.root, 'selected.gguf')
  fs.writeFileSync(file, f.bytes)
  await f.policy.require(f.source)
  assert.equal(f.calls(), 0)
  fs.writeFileSync(file, Buffer.alloc(f.bytes.length, 7))
  await assert.rejects(f.policy.require(f.source), /MODEL_SETUP_REQUIRED/)
  fs.unlinkSync(file)
  await assert.rejects(f.policy.require(f.source), /MODEL_SETUP_REQUIRED/)
  assert.equal(f.calls(), 0)
})

test('partial download and a 100 percent progress event do not establish local readiness', async t => {
  const f = fixture(t)
  f.policy.download = async (_, progress) => { progress({ percentage: 100 }); fs.writeFileSync(path.join(f.root, 'selected.gguf'), 'partial') }
  await assert.rejects(f.policy.require(f.source, { allowDownloads: true, onProgress: () => {} }), /failed size\/checksum verification/)
})

test('unknown model selection never silently becomes the default or another cached model', () => {
  const selected = { name: 'two-billion' }
  assert.equal(exactLanguageSource('2B', { '2B': selected }), selected)
  assert.throws(() => exactLanguageSource('unavailable', { '2B': selected }), /selected language model is unavailable/)
})

test('all shards must be complete in the same directory', async t => {
  const f = fixture(t)
  const shard = { expectedSize: f.bytes.length, sha256Checksum: f.source.sha256Checksum }
  const model = { ...f.source, shardMetadata: [{ ...shard, filename: 'part-1.gguf' }, { ...shard, filename: 'part-2.gguf' }] }
  fs.writeFileSync(path.join(f.root, 'part-1.gguf'), f.bytes)
  await assert.rejects(f.policy.require(model), /MODEL_SETUP_REQUIRED/)
  fs.writeFileSync(path.join(f.root, 'part-2.gguf'), f.bytes)
  assert.equal(await f.policy.require(model), path.join(f.root, 'part-1.gguf'))
})
