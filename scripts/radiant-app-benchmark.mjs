import fs from 'node:fs/promises'
import path from 'node:path'
import crypto from 'node:crypto'
import { spawn } from 'node:child_process'

const [mode, root, executable, onlyLane] = process.argv.slice(2)
if (!root?.startsWith('/')) throw new Error('Pass an absolute isolated benchmark workspace')
const hash = async file => crypto.createHash('sha256').update(await fs.readFile(file)).digest('hex')
const run = (command, args, options = {}) => new Promise((resolve, reject) => {
  const child = spawn(command, args, { stdio: ['ignore', 'pipe', 'pipe'], detached: true, ...options })
  const chunks = []
  const timer = setTimeout(() => {
    try { process.kill(-child.pid, 'SIGTERM') } catch {}
  }, 10 * 60 * 1000)
  child.stdout.on('data', chunk => { chunks.push(chunk); options.stdout?.(chunk) })
  child.stderr.on('data', chunk => { chunks.push(chunk); options.stderr?.(chunk) })
  child.on('error', error => { clearTimeout(timer); reject(error) })
  child.on('exit', code => { clearTimeout(timer); code === 0 ? resolve(Buffer.concat(chunks).toString()) : reject(new Error(`${command} exited ${code}: ${Buffer.concat(chunks).toString().slice(-3000)}`)) })
})
const lanes = [
  ...['default', 'cpu', 'gpu', 'ane'].map(compute => ({ id: `native-${compute}`, args: ['--backend', 'native', '--native-compute', compute] })),
  ...['sdk', 'fabricDirect'].flatMap(route => ['parakeet', 'transcribepsy'].flatMap(model =>
    (model === 'parakeet' ? ['cpu', 'metal', 'coreml'] : ['cpu', 'metal']).map(acceleration => ({
      id: `${route}-${model}-${acceleration}`, args: ['--backend', 'qvac', '--speech-route', route, '--speech-model', model, '--acceleration', acceleration]
    }))))
]
if (mode === 'fixtures') {
  const inputPath = name => {
    const value = process.env[name]
    if (!value || !path.isAbsolute(value)) throw new Error(`Set ${name} to its absolute local path`)
    return value
  }
  const fixtureManifest = inputPath('RADIANT_FIXTURE_MANIFEST')
  const parakeet = inputPath('RADIANT_PARAKEET_MODEL')
  const transcribepsy = inputPath('RADIANT_TRANSCRIBEPSY_MODEL')
  const coreml = inputPath('RADIANT_PARAKEET_COREML')
  await fs.mkdir(path.join(root, 'fixtures'), { recursive: true })
  const previous = JSON.parse(await fs.readFile(fixtureManifest))
  // Selection is fixed before running any engine. Preserve reference and source attribution.
  const clean = ['en_us', 'it_it'].flatMap(language => ['MALE', 'FEMALE'].flatMap(gender =>
    previous.samples.filter(s => s.language === language && s.condition === 'clean' && s.gender === gender).slice(0, 3)))
  if (clean.length !== 12) throw new Error('Expected twelve balanced clean public fixtures')
  const ids = [...clean.map(s => s.id), 'en_us-01-noise10', 'en_us-01-telephone', 'it_it-01-noise10', 'it_it-01-telephone']
  const samples = []
  for (const id of ids) {
    const source = previous.samples.find(sample => sample.id === id)
    if (!source || await hash(source.wav) !== source.audioSHA256) throw new Error(`Source fixture checksum mismatch: ${id}`)
    const destination = path.join(root, 'fixtures', `${id}.wav`)
    await fs.copyFile(source.wav, destination)
    samples.push({ ...source, path: destination, wav: undefined, pcm: undefined,
      sha256: await hash(destination), reference: source.rawReference ?? source.reference })
  }
  const longSources = previous.samples.filter(s => s.language === 'en_us' && s.condition === 'clean').slice(0, 6)
  for (const item of longSources) if (await hash(item.wav) !== item.audioSHA256) throw new Error('Long source checksum mismatch')
  const playlist = path.join(root, 'fixtures', 'long-concat.txt')
  await fs.writeFile(playlist, longSources.map(s => `file '${s.wav.replaceAll("'", "'\\''")}'`).join('\n'))
  const longPath = path.join(root, 'fixtures', 'en-long-boundary.wav')
  await run('ffmpeg', ['-nostdin', '-y', '-f', 'concat', '-safe', '0', '-i', playlist, '-c:a', 'pcm_s16le', '-ar', '16000', '-ac', '1', longPath])
  samples.push({ id: 'en-long-boundary', path: longPath, reference: longSources.map(s => s.rawReference ?? s.reference).join(' '),
    condition: 'concatenated-clean-chunk-boundary', durationSeconds: longSources.reduce((n,s)=>n+s.durationSeconds,0),
    sha256: await hash(longPath), sourceIDs: longSources.map(s=>s.sourceID) })
  await fs.writeFile(path.join(root, 'manifest.json'), JSON.stringify({ source: previous.datasetSources,
    selection: 'Fixed first three male and first three female clean samples per language (English/Italian), one noise10 and one telephone variant per language, plus concatenation of first six English clean samples. Chosen before final engine runs.',
    license: 'FLEURS CC-BY-4.0. Previous pinned download checksums preserved.', samples }, null, 2))
  const modelRoot = path.join(root, 'cache', 'Models')
  await fs.mkdir(modelRoot, { recursive: true })
  const assets = [
    [parakeet, 'parakeet-tdt-0.6b-v3.q8_0.gguf'],
    [transcribepsy, 'transcribepsy-250m-eu-sub.gguf']
  ]
  const provenance = []
  for (const [source, name] of assets) {
    const dest = path.join(modelRoot, name)
    await fs.copyFile(source, dest, fs.constants.COPYFILE_FICLONE)
    provenance.push({ source, destination: dest, bytes: (await fs.stat(dest)).size, sha256: await hash(dest) })
  }
  await fs.cp(coreml, path.join(modelRoot, 'source-encoder.mlmodelc'), { recursive: true, mode: fs.constants.COPYFILE_FICLONE })
  await fs.writeFile(path.join(root, 'model-provenance.json'), JSON.stringify(provenance, null, 2))
  console.log(JSON.stringify({ fixtures: samples.length, seconds: samples.reduce((n,s)=>n+s.durationSeconds,0), models: provenance.map(p=>p.destination) }))
} else if (mode === 'run') {
  if (!executable?.startsWith('/')) throw new Error('Pass absolute packaged app executable')
  const receipt = { executable, executableSHA256: await hash(executable), startedAt: new Date().toISOString(), lanes: [] }
  for (const lane of lanes.filter(l=> !onlyLane || l.id === onlyLane)) {
    const output = path.join(root, 'lanes', lane.id)
    await fs.mkdir(output, { recursive: true })
    const args = ['benchmark-speech', '--manifest', path.join(root, 'manifest.json'), '--output', output,
      '--cache', path.join(root, 'cache'), '--repeats', '3', ...lane.args]
    if (process.env.RADIANT_BENCHMARK_VISIBLE === '1') args.push('--visible')
    const start = performance.now()
    let stdout = '', stderr = '', error
    console.log(`BEGIN ${lane.id}`)
    try { await run(executable, args, { stdout: b=>stdout+=b, stderr: b=>stderr+=b }) }
    catch (e) { error = e.message }
    await fs.writeFile(path.join(output, 'stdout.log'), stdout)
    await fs.writeFile(path.join(output, 'stderr.log'), stderr)
    receipt.lanes.push({ id: lane.id, args, seconds: (performance.now()-start)/1000, error })
    await fs.writeFile(path.join(root, `execution-${onlyLane ?? 'matrix'}.json`), JSON.stringify(receipt, null, 2))
    console.log(`END ${lane.id} ${error ? 'FAILED '+error : 'OK'}`)
  }
} else if (mode === 'report') {
  const summary = []
  const median = values => { const sorted = values.filter(Number.isFinite).sort((a,b)=>a-b); return sorted.length ? sorted[Math.floor(sorted.length/2)] : null }
  for (const lane of lanes) {
    const result = await fs.readFile(path.join(root, 'lanes', lane.id, 'result.json')).then(JSON.parse).catch(()=>null)
    if (!result) { summary.push({id:lane.id,state:'not-tested'}); continue }
    const rows = result.runs?.filter(r=>!r.error) ?? []
    const warm = rows.filter(r=>!r.coldModel)
    const sum = key => rows.reduce((n,r)=>n+(r[key]??0),0)
    const diagnostics = [...new Set((result.engineMetrics??[]).map(m=>m.diagnostics?.selectedBackend).filter(Boolean))]
    summary.push({ id:lane.id,state:result.passed?'passed':'failed',runs:rows.length,error:result.error,
      readinessSeconds:result.readinessVerificationSeconds,coldPrepareSeconds:rows.find(r=>r.coldModel)?.prepareSeconds,
      warmMedianPipelineSeconds:median(warm.map(r=>r.pipelineSeconds)),warmMedianRTF:median(warm.map(r=>r.realTimeFactor)),
      warmWeightedRTF:warm.reduce((n,r)=>n+r.pipelineSeconds,0)/warm.reduce((n,r)=>n+r.audioSeconds,0),
      audioSeconds:sum('audioSeconds'),pipelineSeconds:sum('pipelineSeconds'),
      weightedWER:sum('wordEdits')/sum('referenceWords'),weightedCER:sum('characterEdits')/sum('referenceCharacters'),
      referenceWordsPerRepeat:sum('referenceWords')/result.repeats,
      conditions:[...new Set(rows.map(r=>r.condition))].map(condition=>{const subset=rows.filter(r=>r.condition===condition);return {condition,
        wer:subset.reduce((n,r)=>n+r.wordEdits,0)/subset.reduce((n,r)=>n+r.referenceWords,0),
        cer:subset.reduce((n,r)=>n+r.characterEdits,0)/subset.reduce((n,r)=>n+r.referenceCharacters,0)}}),
      diagnostics,npuHardwareVerified:false,result:path.join('lanes',lane.id,'result.json') })
  }
  for (const route of ['sdk', 'fabricDirect']) summary.push({ id:`${route}-transcribepsy-coreml`,state:'unsupported',
    reason:'Packaged @qvac/asr-ggml 0.10.0 CTC binding does not support this Core ML encoder path. The app rejects this selection; no fallback or synthetic result is counted.' })
  await fs.writeFile(path.join(root, 'summary.json'), JSON.stringify({generatedAt:new Date().toISOString(),
    limits:['Cold means a new runtime/unloaded model, not a cold OS filesystem cache. Readiness preflight already touches and loads the weights.',
      'Small fixed public sample set, not the complete FLEURS evaluation. Number expansion remains counted by literal normalized WER.',
      'Core ML compute policy requests ANE eligibility; no hardware counter proof of physical NPU use.',
      'transcribepsy Core ML is unsupported by this app binding, even though standalone vendor engines may provide it.'],summary},null,2))
  const esc = value => String(value ?? '').replace(/[&<>"']/g, c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]))
  const scope = await fs.readFile(path.join(root, 'evidence-scope.json')).then(JSON.parse).catch(()=>null)
  const scopeNotice = scope ? `<p><strong>${esc(scope.scope)}</strong> <a href="evidence-scope.json">Exact scope, executable hash and dependency receipt</a>.</p>` : ''
  const number = (value, digits=3) => Number.isFinite(value) ? value.toFixed(digits) : '—'
  const rows = summary.map(s=>`<tr data-lane="${esc(s.id)}" data-state="${esc(s.state)}"><td><a href="${esc(s.result??'#')}">${esc(s.id)}</a></td><td>${esc(s.state)}${s.error?`<details><summary>Error</summary>${esc(s.error)}</details>`:''}</td><td>${s.runs??0}</td><td>${number(s.readinessSeconds)}</td><td>${number(s.coldPrepareSeconds)}</td><td>${number(s.warmWeightedRTF,4)}</td><td>${number(s.weightedWER*100,2)}%</td><td>${number(s.weightedCER*100,2)}%</td><td>${esc(s.diagnostics?.join(', ') || 'Core ML policy only')}</td></tr>`).join('')
  await fs.writeFile(path.join(root, 'REPORT.html'), `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Radiant app speech benchmark</title>
<style>body{font:16px Arial,sans-serif;color:#203432;background:#f7faf9;margin:30px;max-width:1400px}h1{font-size:28px}p{line-height:1.5;max-width:1000px}table{border-collapse:collapse;background:white;width:100%}td,th{text-align:left;padding:10px;border-bottom:1px solid #dce6e2;font-size:13px}th{background:#eaf2ef}a{color:#116c61}input,select{padding:8px;font:inherit;margin:0 8px 16px 0}.scroll{overflow:auto}details{max-width:280px}li{margin-bottom:8px}@media(max-width:600px){body{margin:16px}}@media print{input,select{display:none}}</style>
<h1>QVAC Radiant · app speech benchmark</h1>${scopeNotice}<p>Each result was persisted by the app's production recording queue using identical public reference audio. Model loading, conversion, chunking, transcript assembly and JSON/Markdown persistence are included. The timing adapter observes real engines. This harness does not simulate a microphone or prove ordinary GUI import, shortcut permissions, or insertion.</p>
<p><a href="manifest.json">Fixture references and attribution</a> · <a href="model-provenance.json">Copied model hashes</a> · <a href="summary.json">Machine-readable summary</a>. Each lane links its exact app version, build, hardware, outputs and timing evidence. Execution receipts separately contain executable SHA-256.</p>
<input id="search" placeholder="Filter engine or route" aria-label="Filter engine or route"><select id="status" aria-label="Execution state"><option value="">All states</option><option>passed</option><option>failed</option><option>not-tested</option><option>unsupported</option></select>
<div class="scroll"><table><thead><tr><th>App lane</th><th>State</th><th>Jobs</th><th>Readiness s</th><th>Cold load s</th><th>Warm RTF ↓</th><th>WER ↓</th><th>CER ↓</th><th>Reported execution</th></tr></thead><tbody>${rows}</tbody></table></div>
<h2>Interpretation</h2><ul><li>RTF is pipeline seconds divided by audio seconds. Lower is faster. Warm RTF is weighted by audio duration, excluding the first cold job. Readiness includes integrity checks and initial model verification. Cold load is a new model/runtime with files already cached; it is not an uncached network download.</li><li>Three repeats measure repeatability, not three times as many independent speakers. The fixed public subset is not a full FLEURS benchmark. Inspect clean, noise, telephone and chunk-boundary scores separately in the JSON. Literal WER normalizes case and punctuation; number spelling differences still count.</li><li>CPU/GPU/ANE rows for native Core ML are requested compute policies. Apple may partition execution. QVAC Core ML reports encoderUsedCoreml, not physical Neural Engine utilization. NPU hardware execution was not independently measured.</li><li>transcribepsy Core ML is unsupported in both app routes because the packaged binding lacks its CTC Core ML path. There is no measured winner for that combination. CUDA/Vulkan/Android NPUs are outside this Apple hardware run.</li><li>Diarization is disabled to isolate transcription. These measurements do not establish long meeting diarization accuracy or every possible recording length.</li></ul>
<script>const search=document.querySelector('#search'),status=document.querySelector('#status');function filter(){for(const row of document.querySelectorAll('tbody tr'))row.hidden=!(row.dataset.lane.toLowerCase().includes(search.value.toLowerCase())&&(!status.value||row.dataset.state===status.value))}search.oninput=filter;status.onchange=filter;</script>`)
  console.log(JSON.stringify(summary,null,2))
} else throw new Error('Use fixtures, run, or report')
