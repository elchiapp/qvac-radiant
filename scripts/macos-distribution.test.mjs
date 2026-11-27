import test from 'node:test'
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'
import { minimumMacOS, versionExceeds, forbiddenPayload, signingArguments } from './macos-bundle.mjs'

test('parses deployment targets, not dylib current versions', () => {
  assert.equal(minimumMacOS('cmd LC_BUILD_VERSION\n platform 1\n minos 13.0\n sdk 26.5\nLoad command 4\n current version 1700.0.0'), '13.0')
  assert.equal(minimumMacOS('cmd LC_VERSION_MIN_MACOSX\n version 15.0\n sdk 26.5'), '15.0')
  assert.equal(minimumMacOS('cmd LC_ID_DYLIB\n current version 2026.0'), null)
})
test('compares deployment versions numerically', () => {
  assert.equal(versionExceeds('15.1', '15.0'), true)
  assert.equal(versionExceeds('13.0', '15.0'), false)
  assert.equal(versionExceeds('15.0.0', '15.0'), false)
})
test('rejects credentials, model weights, recordings and private checkout data', () => {
  for (const file of ['AuthKey.p8', 'cert.p12', '.env', '.dropsift-private/secret', '.git/config', 'model.gguf', 'mic.caf', 'test.wav']) assert.equal(forbiddenPayload(file), true, file)
  for (const file of ['bridge.mjs', 'LICENSE', 'qvac.bare', 'logo.png', 'PrivateKeySchema.js']) assert.equal(forbiddenPayload(file), false, file)
})
test('release mode never falls back to ad-hoc signing', () => {
  assert.throws(() => signingArguments({ identity: '-', release: true }))
  assert.throws(() => signingArguments({ release: true }))
  assert.throws(() => signingArguments({ identity: 'Apple Development: Test', release: true }))
  const args = signingArguments({ identity: 'Developer ID Application: Explicit Approved Identity', release: true, entitlements: '/test/strict.plist' })
  assert.ok(args.includes('--timestamp'))
  assert.ok(args.includes('runtime'))
  assert.equal(args.includes('--deep'), false)
})
test('all icon exports match the shared master artwork', () => {
  const output = execFileSync(process.execPath, [new URL('./render-app-icons.mjs', import.meta.url).pathname, '--check'], { encoding: 'utf8' })
  assert.match(output, /match the master artwork/)
  for (const [file, colorType] of [
    ['../Packaging/DropsiftIcon.png', 6],
    ['../Mobile/Assets/MobileAssets.xcassets/AppIcon.appiconset/AppIcon-1024.png', 2],
    ['../Mobile/Assets/WatchAssets.xcassets/AppIcon.appiconset/WatchIcon-1024.png', 2]
  ]) {
    const png = fs.readFileSync(new URL(file, import.meta.url))
    assert.equal(png.readUInt32BE(16), 1024)
    assert.equal(png.readUInt32BE(20), 1024)
    assert.equal(png[25], colorType, file + ': transparent Mac / opaque mobile')
  }
})

test('QVAC Radiant display identity keeps all existing bundle identifiers', () => {
  const property = (file, name) => execFileSync('/usr/libexec/PlistBuddy', ['-c', `Print :${name}`,
    new URL('../' + file, import.meta.url).pathname], { encoding: 'utf8' }).trim()
  for (const [file, bundleID] of [
    ['Packaging/Info.plist', 'com.elchiapp.dropsift'],
    ['Sources/dropsift/Info.plist', 'com.elchiapp.dropsift'],
  ]) {
    assert.equal(property(file, 'CFBundleName'), 'QVAC Radiant')
    assert.equal(property(file, 'CFBundleIdentifier'), bundleID)
  }
  for (const file of ['Mobile/iOS/Info.plist', 'Mobile/Watch/Info.plist']) {
    assert.equal(property(file, 'CFBundleDisplayName'), 'QVAC Radiant')
  }
  const config = fs.readFileSync(new URL('../Sources/dropsift/Config.swift', import.meta.url), 'utf8')
  assert.match(config, /appendingPathComponent\("DropSift", isDirectory: true\)/)
  assert.match(config, /\.config\/dropsift\/config\.json/)
  assert.match(config, /Library\/Caches\/Dropsift\/Models/)
  assert.equal(config.includes('appendingPathComponent("QVAC Radiant"'), false)
  for (const script of ['package-macos.sh', 'notarize-macos.sh']) {
    const text = fs.readFileSync(new URL('./' + script, import.meta.url), 'utf8')
    assert.match(text, /Print :CFBundleName/)
    assert.equal(text.includes('$DIST_DIR/DropSift.app.zip'), false)
  }
})

test('iPhone and Watch accents use the same adaptive jade values', () => {
  for (const file of ['MobileAssets', 'WatchAssets']) {
    const data = JSON.parse(fs.readFileSync(new URL(`../Mobile/Assets/${file}.xcassets/AccentColor.colorset/Contents.json`, import.meta.url)))
    assert.equal(data.colors.length, 2)
    for (const [entry, hex] of [[data.colors[0], '16746B'], [data.colors[1], '77C4B6']]) {
      for (const [index, channel] of ['red', 'green', 'blue'].entries()) {
        assert.ok(Math.abs(Number(entry.color.components[channel]) - parseInt(hex.slice(index * 2, index * 2 + 2), 16) / 255) < 0.001)
      }
    }
    assert.deepEqual(data.colors[1].appearances, [{ appearance: 'luminosity', value: 'dark' }])
  }
})
