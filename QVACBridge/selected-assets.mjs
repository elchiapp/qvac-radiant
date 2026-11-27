// Shared, injected I/O policy. Cache checks never contact a registry or URL.
// Runtime calls are local-only. Only onboarding explicitly allows downloads.
export class SelectedAssets {
  constructor ({ fs, path, crypto, Buffer, root, download }) {
    Object.assign(this, { fs, path, crypto, Buffer, root, download })
    this.verified = new Map()
    this.downloadRequests = 0
  }

  files (directory = this.root) {
    if (!this.fs.existsSync(directory)) return []
    const result = []
    for (const name of this.fs.readdirSync(directory)) {
      const file = this.path.join(directory, name)
      const stat = this.fs.lstatSync(file)
      if (stat.isDirectory()) result.push(...this.files(file))
      else if (stat.isFile()) result.push(file)
    }
    return result
  }

  valid (file, spec) {
    try {
      const stat = this.fs.statSync(file)
      if (!stat.isFile() || stat.size !== spec.expectedSize || !/^[a-f0-9]{64}$/i.test(spec.sha256Checksum)) return false
      const identity = `${stat.size}:${stat.mtimeMs}:${stat.ctimeMs}`
      const key = `${file}:${spec.sha256Checksum}`
      if (this.verified.get(key) === identity) return true
      const hash = this.crypto.createHash('sha256')
      const buffer = this.Buffer.alloc(1024 * 1024)
      const fd = this.fs.openSync(file, 'r')
      try {
        let count, offset = 0
        // Node treats null as the current position; Bare treats it as zero.
        // Explicit offsets are portable and guarantee bounded EOF progress.
        while ((count = this.fs.readSync(fd, buffer, 0, buffer.length, offset)) > 0) {
          hash.update(buffer.subarray(0, count))
          offset += count
        }
      } finally { this.fs.closeSync(fd) }
      if (hash.digest('hex') !== spec.sha256Checksum) return false
      this.verified.set(key, identity)
      return true
    } catch { return false }
  }

  find (source) {
    const specs = source.shardMetadata?.length ? source.shardMetadata : [{ ...source,
      filename: this.path.basename(source.registryPath ?? source.src.split('?')[0]) }]
    const files = this.files()
    for (const primary of files) {
      if (!this.path.basename(primary).endsWith(specs[0].filename) || !this.valid(primary, specs[0])) continue
      const directory = this.path.dirname(primary)
      if (specs.every(spec => files.some(file => this.path.dirname(file) === directory
        && this.path.basename(file).endsWith(spec.filename) && this.valid(file, spec)))) return primary
    }
    return null
  }

  async require (source, { allowDownloads = false, onProgress = () => {} } = {}) {
    const cached = this.find(source)
    if (cached) return cached
    if (!allowDownloads) throw new Error(`[MODEL_SETUP_REQUIRED] Selected model is missing or incomplete: ${source.name}`)
    this.downloadRequests++
    await this.download(source, onProgress)
    const downloaded = this.find(source)
    if (!downloaded) throw new Error(`[MODEL_SETUP_REQUIRED] Selected model failed size/checksum verification: ${source.name}`)
    return downloaded
  }
}

export function exactLanguageSource (modelID, sources) {
  const source = sources[modelID]
  if (!source) throw new Error(`[MODEL_SETUP_REQUIRED] The selected language model is unavailable: ${modelID}`)
  return source
}
